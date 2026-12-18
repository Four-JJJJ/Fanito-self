import AppKit
import SwiftUI

final class DisplaySettings: SettingsPage {
    private struct Preferences: Equatable {
        let menu: MenuBarPreferences
        let order: [SystemBlockID]
        let visible: Set<SystemBlockID>
        /// 面板里的温度图和 CPU 占用排行，没存过时显示
        let showsTemperature: Bool
        let showsProcesses: Bool

        init(defaults: UserDefaults) {
            menu = MenuBarPreferences(defaults)
            order = SystemBlockOrder.decode(defaults.string(forKey: PreferenceKey.panelBlockOrder) ?? "")
            visible = Set(order.filter { defaults.object(forKey: $0.visibilityPreference) as? Bool ?? true })
            showsTemperature = defaults.object(forKey: PreferenceKey.showTemperature) as? Bool ?? true
            showsProcesses = defaults.object(forKey: PreferenceKey.showProcessList) as? Bool ?? true
        }
    }

    private var preferences: Preferences?
    private var preview: MenuBarPreview?
    private var clock: Timer?
    private var menuSection: FanitoFormSection?
    private let list = MenuMetricList(frame: NSRect(x: 0, y: 0, width: 572, height: 0))
    private let body = MenuMetricList(frame: .zero)
    private let more = MenuDisclosureButton()
    private var rows: [MenuBarValue: MenuMetricRow] = [:]
    private var motion: MenuMetricAnimation?
    private var expanded = false
    private var cells: [BlockCell] = []
    private var sectionCells: (temperature: BlockCell, processes: BlockCell)?

    override func didShow() {
        clock?.invalidate()
        preview?.updateClock()
        let minute = floor(Date.now.timeIntervalSinceReferenceDate / 60) + 1
        let timer = Timer(fire: Date(timeIntervalSinceReferenceDate: minute * 60), interval: 60, repeats: true) {
            [weak self] _ in
            MainActor.assumeIsolated { self?.preview?.updateClock() }
        }
        clock = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    override func didHide() {
        clock?.invalidate()
        clock = nil
        motion?.stop()
        motion = nil
    }

    override func refresh() {
        refresh(defaults: .standard)
    }

    func refresh(defaults: UserDefaults) {
        let settings = Preferences(defaults: defaults)
        let items = MenuBarStrip.Item.visible(settings.menu, monitor: monitor)
        if let previous = preferences, previous.order == settings.order, let preview {
            preview.update(items: items)
            preferences = settings
            let reordered = previous.menu.enabled != settings.menu.enabled
            if reordered || previous.menu.order != settings.menu.order {
                layoutMetrics(settings.menu, defaults: defaults, animated: reordered && expanded, reorder: reordered)
            }
            // 风扇转速的开关也会改变温度图标，复用卡片时同步刷新内容。
            for row in rows.values where row.isOpen {
                for case let tile as DisplayStyleButton in row.details.subviews {
                    tile.update(item: reading(row.metric, tile.option, settings.menu),
                                selected: settings.menu.style(for: row.metric) == tile.option)
                }
                if previous.menu != settings.menu {
                    row.updatePicker(settings.menu)
                }
            }
            guard previous != settings else { return }
            for (id, cell) in zip(settings.order, cells) { cell.update(isOn: settings.visible.contains(id)) }
            sectionCells?.temperature.update(isOn: settings.showsTemperature)
            sectionCells?.processes.update(isOn: settings.showsProcesses)
            return
        }
        preferences = settings
        let preview = MenuBarPreview(items: items)
        self.preview = preview
        preview.onSelect = { [weak self] metric in
            guard let self, preferences?.menu.enabled.contains(metric) == true else { return }
            toggle(metric, defaults: defaults)
        }
        let menu = FanitoFormSection(title: FanitoLocalization.string("Menu bar"), rows: [preview, list])
        menuSection = menu
        body.clipsToBounds = true
        // 悬停底色伸进卡片内边距，行内容和分隔线保持原来的对齐位置。
        body.frame = list.bounds.insetBy(dx: -14, dy: 0)
        body.bounds.origin.x = body.frame.minX
        list.subviews = [body, more]
        layoutMetrics(settings.menu, defaults: defaults)
        let temperature = BlockCell(title: FanitoLocalization.string("Temperature"), symbol: "thermometer.medium",
                                    key: PreferenceKey.showTemperature, isOn: settings.showsTemperature)
        let processes = BlockCell(title: FanitoLocalization.string("Top CPU Apps"), symbol: "chart.bar.yaxis",
                                  key: PreferenceKey.showProcessList, isOn: settings.showsProcesses)
        sectionCells = (temperature, processes)
        cells = settings.order.map { id in
            let key = id == .cpu || id == .gpu ? id.rawValue.uppercased() : id.rawValue.capitalized
            return BlockCell(title: FanitoLocalization.string(key), symbol: id.symbol, key: id.visibilityPreference,
                             isOn: settings.visible.contains(id))
        }
        let blocks = SettingsGrid(
            title: FanitoLocalization.string("Panel"),
            cells: [temperature, processes] + cells,
            footer: FanitoLocalization.string("Same order as the panel. Drag blocks in the panel to rearrange them.")
        )
        setSections([menu, blocks])
    }


    private func reading(_ metric: MenuBarValue, _ style: MenuBarDisplayStyle, _ menu: MenuBarPreferences) -> MenuBarStrip.Item {
        MenuBarStrip.Item(metric, style: style, fanValue: menu.fan, monitor: monitor,
                          language: FanitoLocalization.currentLanguage, settings: menu, preview: true)
    }

    private func toggle(_ metric: MenuBarValue, defaults: UserDefaults) {
        guard let menu = preferences?.menu, let row = rows[metric] else { return }
        row.isOpen.toggle()
        layoutMetrics(menu, defaults: defaults, animated: true)
    }

    private func layoutMetrics(_ menu: MenuBarPreferences, defaults: UserDefaults,
                               animated: Bool = false, reorder: Bool = false) {
        guard let section = menuSection else { return }
        motion?.stop()
        motion = nil
        let metrics = expanded ? menu.order : menu.visible
        more.isHidden = menu.enabled.count == menu.order.count
        var targetHeight: CGFloat = 0
        let language = FanitoLocalization.currentLanguage
        let draggable = metrics.count > 1
        for metric in metrics {
            let row = rows[metric] ?? MenuMetricRow(metric, defaults: defaults)
            rows[metric] = row
            // 只开合其他行时，保留已有卡片和正在播放的预览。
            let reuseDetails = row.draggable == draggable && row.targetHeight > 0
            row.update(draggable: draggable, enabled: menu.enabled.contains(metric))
            row.onClick = { [weak self] in self?.toggle(metric, defaults: defaults) }
            row.onBeginDrag = { [weak self] in
                guard let motion = self?.motion, motion.isAnimating else { return }
                motion.stop()
                motion.currentProgress = 1
            }
            row.onMove = { index in menu.move(metric, to: menu.order[index], defaults: defaults) }
            if row.superview == nil {
                body.addSubview(row)
                body.addSubview(row.details)
                body.addSubview(row.rule)
            }
            if !row.isOpen {
                row.targetHeight = 0
            } else if !reuseDetails {
                row.targetHeight = configureDetails(row, menu: menu, defaults: defaults, language: language)
            }
            targetHeight += row.frame.height + row.targetHeight
        }
        more.update(expanded: expanded)
        more.onPress = { [weak self] in
            guard let self, let settings = preferences else { return }
            expanded.toggle()
            layoutMetrics(settings.menu, defaults: defaults, animated: true)
        }
        let startHeight = body.frame.height
        let heights = rows.mapValues { $0.details.frame.height }
        var needsReorder = reorder
        // 卡片、按钮、滚动区和窗口必须用同一帧的高度，避免可见按钮落在父视图点击范围之外。
        let step: (CGFloat) -> Void = { [weak self] progress in
            guard let self else { return }
            var y: CGFloat = 0
            for metric in menu.order {
                guard let row = rows[metric], row.superview != nil else { continue }
                if progress == 1 && !metrics.contains(metric) {
                    row.isOpen = false
                    row.targetHeight = 0
                    row.removeFromSuperview()
                    row.details.removeFromSuperview()
                    row.rule.removeFromSuperview()
                    row.details.subviews = []
                    row.details.frame.size.height = 0
                    continue
                }
                if needsReorder && row.window?.isVisible == true {
                    row.place(at: y, animated: true)
                } else {
                    row.frame.origin.y = y
                }
                y += row.frame.height
                let start = heights[metric] ?? 0
                let h = start + (row.targetHeight - start) * progress
                row.details.frame = NSRect(x: 0, y: y, width: 572, height: h)
                if progress == 1 && h == 0 { row.details.subviews = [] }
                y += h
                row.rule.frame.origin.y = y - row.rule.frame.height
            }
            // 排序只启动一次，后续各行随详情的实际高度移动。
            needsReorder = false
            let height = startHeight + (targetHeight - startHeight) * progress
            body.frame.size.height = height
            more.frame.origin.y = height + 2
            list.frame.size.height = more.isHidden ? height : more.frame.maxY
            section.layoutRows()
            if section.superview != nil { updateLayout(animated: false, animateWindow: false) {} }
        }
        if animated, window?.isVisible == true, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            motion = MenuMetricAnimation(duration: 0.2, curve: .easeInOut, step: step)
            motion?.start()
        } else {
            step(1)
        }
    }

    private func configureDetails(_ row: MenuMetricRow, menu: MenuBarPreferences,
                                  defaults: UserDefaults, language: AppLanguage) -> CGFloat {
        let metric = row.metric
        row.details.subviews = []
        var y: CGFloat = 0
        let left: CGFloat = row.draggable ? 50 : 26
        let styles = metric.styles
        let available = 572 - left - 8 * CGFloat(styles.count - 1)
        let bothWidth = (572 - left - 16) / 3 + 18
        let width = styles.contains(.both) ? (available - bothWidth) / CGFloat(styles.count - 1)
                                           : available / CGFloat(styles.count)
        var x = left
        for style in styles {
            let item = reading(metric, style, menu)
            let tile = DisplayStyleButton(item: item, option: style, selected: menu.style(for: metric) == style,
                                          width: style == .both ? bothWidth : width)
            tile.onPress = { defaults.set(style.rawValue, forKey: metric.styleKey) }
            tile.frame.origin = NSPoint(x: x, y: y)
            row.details.addSubview(tile)
            x += tile.frame.width + 8
        }
        y += 68
        let title = metric.title(language: language)
        let picker: FanitoMenuPicker?
        switch metric {
        case .fanSpeed:
            picker = FanitoMenuPicker(title: FanitoLocalization.string("With several fans"),
                selection: menu.fan, options: MenuBarFanValue.allCases.map { ($0, $0.title(language: language)) }
            ) { defaults.set($0.rawValue, forKey: PreferenceKey.menuBarFanValue) }
        case .memory, .storage:
            picker = FanitoMenuPicker(title: title, selection: metric == .memory ? menu.memory : menu.storage,
                options: MenuBarCapacity.allCases.map { ($0, $0.title(for: metric)) }
            ) { defaults.set($0.rawValue, forKey: metric.capacityKey) }
        default: picker = nil
        }
        if let picker {
            picker.frame.origin = NSPoint(x: 572 - picker.frame.width, y: y + 8)
            row.details.addSubview(picker)
            y += picker.frame.height + 8
        }
        return y + 14
    }
}

private final class MenuMetricAnimation: NSAnimation {
    private let step: (CGFloat) -> Void

    init(duration: TimeInterval, curve: NSAnimation.Curve, step: @escaping (CGFloat) -> Void) {
        self.step = step
        super.init(duration: duration, animationCurve: curve)
        animationBlockingMode = .nonblocking
        frameRate = 0
    }

    required init?(coder: NSCoder) { nil }

    override var currentProgress: NSAnimation.Progress {
        didSet {
            MainActor.assumeIsolated {
                step(currentProgress == 1 ? 1 : CGFloat(currentValue))
            }
        }
    }
}

private final class MenuDisclosureButton: SettingsButton {
    private let label = SettingsLabel("", size: 12, weight: .medium, color: FanitoSettingsTheme.secondaryText)
    private let arrow = NSImageView()
    private let restingAlpha: CGFloat = 0.72

    init() {
        super.init("", font: .fanito(ofSize: 12, weight: .medium),
                   size: NSSize(width: 572 + 2 * MenuMetricList.outset, height: 30),
                   cornerRadius: 8)
        alphaValue = restingAlpha
        frame.origin.x = -MenuMetricList.outset
        arrow.symbolConfiguration = .init(pointSize: 9, weight: .semibold)
        arrow.contentTintColor = FanitoSettingsTheme.secondaryText
        addSubview(label)
        addSubview(arrow)
    }

    func update(expanded: Bool) {
        title = FanitoLocalization.string(expanded ? "Show less" : "Show more")
        label.stringValue = title
        label.sizeToFit()
        label.frame.origin = NSPoint(x: bounds.midX - (label.frame.width + 16) / 2, y: bounds.midY - label.frame.height / 2)
        arrow.frame = NSRect(x: label.frame.maxX + 5, y: bounds.midY - 6, width: 12, height: 12)
        let content = label.frame.union(arrow.frame)
        setFaceFrame(NSRect(x: content.minX - 9, y: 3, width: content.width + 18, height: bounds.height - 6))
        arrow.image = NSImage(systemSymbolName: expanded ? "chevron.up" : "chevron.down", accessibilityDescription: nil)
    }

    override func mouseEntered(with event: NSEvent) {
        super.mouseEntered(with: event)
        updateOpacity()
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        updateOpacity()
    }

    private func updateOpacity() {
        let target = hovered ? 1 : restingAlpha
        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            alphaValue = target
        } else {
            NSAnimationContext.animate(FanitoMotion.press) { alphaValue = target }
        }
    }

    required init?(coder: NSCoder) { nil }
}

private final class MenuMetricList: NSView {
    static let outset: CGFloat = 8
    override var isFlipped: Bool { true }
}

private final class MenuMetricRow: NSView {
    let metric: MenuBarValue
    var onClick: (() -> Void)?
    var onBeginDrag: (() -> Void)?
    var onMove: ((Int) -> Void)?
    private let toggle: FanitoSwitch
    private(set) var draggable = false
    private let icon = NSImageView()
    private let label: SettingsLabel
    private let arrow = NSImageView(frame: NSRect(x: 554, y: 10, width: 18, height: 18))
    private var accessoryMotion: MenuMetricAnimation?
    let details = MenuMetricList(frame: .zero)
    let rule = NSBox(frame: NSRect(x: 0, y: 0, width: 572, height: 0.5))
    var isOpen = false
    var targetHeight: CGFloat = 0
    private var start: NSPoint?
    private var hover: CGFloat = 0 { didSet { needsDisplay = true } }
    private var hoverMotion: MenuMetricAnimation?
    private var lift: NSBox?
    private var dragging: Bool { lift != nil }
    private var originalY: CGFloat = 0
    private var grabOffset: CGFloat = 0
    override var isFlipped: Bool { true }

    init(_ metric: MenuBarValue, defaults: UserDefaults) {
        self.metric = metric
        let title = metric.title(language: FanitoLocalization.currentLanguage)
        label = SettingsLabel(title)
        toggle = FanitoSwitch(isOn: false) { isOn in
            MenuBarPreferences(defaults).setEnabled(isOn, for: metric, defaults: defaults)
        }
        super.init(frame: NSRect(x: 0, y: 0, width: 572, height: 38).insetBy(dx: -MenuMetricList.outset, dy: 0))
        bounds.origin.x = frame.minX
        details.clipsToBounds = true
        rule.boxType = .custom
        rule.borderWidth = 0
        rule.fillColor = FanitoSettingsTheme.border
        icon.image = switch metric {
        case .fanSpeed: MenuBarIcon.fanImage(side: 16)
        case .disk: NSImage(named: metric.symbol)
        default: NSImage(systemSymbolName: metric.symbol, accessibilityDescription: nil)
        }
        icon.symbolConfiguration = .init(pointSize: 13, weight: .regular)
        addSubview(icon)
        addSubview(label)
        arrow.image = NSImage(systemSymbolName: "chevron.right", accessibilityDescription: nil)
        arrow.symbolConfiguration = .init(pointSize: 10, weight: .semibold)
        arrow.contentTintColor = FanitoSettingsTheme.secondaryText
        addSubview(arrow)
        toggle.setAccessibilityLabel(title)
        toggle.frame.origin.y = bounds.midY - toggle.frame.height / 2
        addSubview(toggle)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.activeInKeyWindow, .mouseEnteredAndExited, .inVisibleRect],
                                       owner: self, userInfo: nil))
    }

    required init?(coder: NSCoder) { nil }

    func update(draggable: Bool, enabled: Bool) {
        self.draggable = draggable
        if !enabled { isOpen = false }
        let tint = FanitoSettingsTheme.primaryText.opacity(enabled ? 1 : 0.45)
        let x: CGFloat = draggable ? 24 : 0
        icon.frame = NSRect(x: x, y: 11, width: 16, height: 16)
        icon.contentTintColor = enabled ? FanitoSettingsTheme.secondaryText : tint
        label.textColor = tint
        label.font = .fanito(ofSize: 13, weight: isOpen ? .semibold : .regular)
        label.sizeToFit()
        label.frame.origin = NSPoint(x: x + 26 - label.alignmentRectInsets.left, y: 19 - label.frame.height / 2)
        updateAccessory(enabled: enabled)
        toggle.state = enabled ? .on : .off
        window?.invalidateCursorRects(for: self)
        needsDisplay = true
    }

    func updatePicker(_ menu: MenuBarPreferences) {
        guard let picker = details.subviews.last as? FanitoMenuPicker else { return }
        switch metric {
        case .fanSpeed: picker.updateSelection(MenuBarFanValue.allCases.firstIndex(of: menu.fan))
        case .memory, .storage:
            picker.updateSelection(MenuBarCapacity.allCases.firstIndex(of: metric == .memory ? menu.memory : menu.storage))
        default: break
        }
    }

    private func updateAccessory(enabled: Bool) {
        accessoryMotion?.stop()
        let startX = toggle.frame.minX
        let rotation = arrow.frameCenterRotation
        // 系统开关右侧有 5pt 透明边距，关闭时让胶囊对齐分隔线。
        let trailingX = rule.frame.maxX + 5 - toggle.frame.width
        let slot = arrow.bounds.width
        let targetX = enabled ? trailingX - 2 * slot : trailingX
        let targetRotation: CGFloat = isOpen ? 90 : 0
        let step: (CGFloat) -> Void = { [weak arrow, weak toggle] progress in
            let x = startX + (targetX - startX) * progress
            toggle?.frame.origin.x = x
            // 开关让出箭头的位置后再淡入，反向滑动时先淡出。
            arrow?.alphaValue = max(0, (trailingX - x) / slot - 1)
            arrow?.frameCenterRotation = rotation + (targetRotation - rotation) * progress
        }
        guard window?.isVisible == true, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,
              startX != targetX || rotation != targetRotation else {
            step(1)
            return
        }
        accessoryMotion = MenuMetricAnimation(duration: 0.18, curve: .easeInOut, step: step)
        accessoryMotion?.start()
    }

    override func resetCursorRects() {
        if toggle.state == .on { addCursorRect(visibleRect, cursor: .pointingHand) }
        if draggable { addCursorRect(NSRect(x: 0, y: 0, width: 20, height: 38), cursor: .openHand) }
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let hit = super.hitTest(point) else { return nil }
        return hit.isDescendant(of: toggle) ? hit : self
    }

    override func mouseEntered(with event: NSEvent) { setHovered(true) }
    override func mouseExited(with event: NSEvent) { setHovered(false) }

    private func setHovered(_ hovered: Bool) {
        hoverMotion?.stop()
        let from = hover
        let to: CGFloat = hovered ? 1 : 0
        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            hover = to
        } else {
            hoverMotion = MenuMetricAnimation(duration: 0.12, curve: .easeOut) { [weak self] progress in
                self?.hover = from + (to - from) * progress
            }
            hoverMotion?.start()
        }
    }

    override func mouseDown(with event: NSEvent) {
        start = event.locationInWindow
        grabOffset = convert(event.locationInWindow, from: nil).y
    }

    override func mouseDragged(with event: NSEvent) {
        guard draggable, let start, let list = superview, dragging || abs(event.locationInWindow.y - start.y) > 3 else { return }
        if !dragging {
            onBeginDrag?()
            originalY = frame.minY
            liftRow(in: list)
        }
        if window?.isKeyWindow == true { NSCursor.closedHand.set() }
        list.autoscroll(with: event)
        let y = list.convert(event.locationInWindow, from: nil).y - grabOffset
        arrange(in: list, at: y, dropping: false)
    }

    override func mouseUp(with event: NSEvent) {
        defer { start = nil }
        guard dragging, let list = superview else {
            if toggle.state == .on && bounds.contains(convert(event.locationInWindow, from: nil)) { onClick?() }
            return
        }
        let point = list.convert(event.locationInWindow, from: nil)
        let inside = list.bounds.contains(point) && (frame.minX...frame.maxX).contains(point.x)
        let index = arrange(in: list, at: inside ? point.y - grabOffset : originalY, dropping: true)
        let backdrop = lift
        lift = nil
        rule.isHidden = false
        needsDisplay = true
        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            backdrop?.removeFromSuperview()
        } else {
            NSAnimationContext.animate(FanitoMotion.press) { backdrop?.alphaValue = 0 } completion: {
                backdrop?.removeFromSuperview()
            }
        }
        setHovered(frame.contains(point))
        window?.invalidateCursorRects(for: self)
        if inside { onMove?(index) }
    }

    private var fullHeight: CGFloat { frame.height + details.frame.height }

    // 排除正在拖的行，用其余各行的完整高度计算插入点，避免让位动画反过来改变目标。
    @discardableResult
    private func arrange(in list: NSView, at y: CGFloat, dropping: Bool) -> Int {
        let others = list.subviews.compactMap { $0 as? MenuMetricRow }
            .filter { $0 !== self }.sorted { $0.frame.minY < $1.frame.minY }
        // 开启和关闭的指标各自在组内排序，拖动不会改变开关状态。
        let preceding = others.prefix { $0.toggle.state == .on && toggle.state == .off }
        let top = preceding.reduce(CGFloat.zero) { $0 + $1.fullHeight }
        var offset = top
        var slot = top
        var index = preceding.count
        for row in others where row.toggle.state == toggle.state {
            let before = y >= offset + row.fullHeight / 2
            row.place(at: before ? offset : offset + fullHeight, animated: true)
            offset += row.fullHeight
            if before {
                index += 1
                slot = offset
            }
        }
        place(at: dropping ? slot : min(max(y, top), offset), animated: dropping)
        return index
    }

    func place(at y: CGFloat, animated: Bool) {
        guard frame.minY != y else { return }
        let delta = y - frame.minY
        for view in [self, details, rule, lift].compactMap({ $0 }) {
            FanitoMotion.reorder(view, to: view.frame.offsetBy(dx: 0, dy: delta), animated: animated)
        }
    }

    private func liftRow(in list: NSView) {
        let backdrop = NSBox(frame: NSRect(x: frame.minX, y: frame.minY, width: frame.width, height: fullHeight))
        backdrop.boxType = .custom
        backdrop.fillColor = FanitoSettingsTheme.popover
        backdrop.borderColor = FanitoSettingsTheme.primaryText.opacity(0.1)
        backdrop.borderWidth = 0.5
        backdrop.cornerRadius = 8
        let shadow = NSShadow()
        shadow.shadowColor = NSColor.black.withAlphaComponent(0.18)
        shadow.shadowOffset = NSSize(width: 0, height: -2)
        shadow.shadowBlurRadius = 6
        backdrop.shadow = shadow
        lift = backdrop
        rule.isHidden = true
        list.addSubview(backdrop)
        list.addSubview(self, positioned: .above, relativeTo: backdrop)
        list.addSubview(details, positioned: .above, relativeTo: self)
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        if hover > 0 && !dragging {
            FanitoSettingsTheme.primaryText.opacity(0.04 * hover).setFill()
            NSBezierPath(roundedRect: bounds.insetBy(dx: 0, dy: 3), xRadius: 8, yRadius: 8).fill()
        }
        if draggable {
            FanitoSettingsTheme.secondaryText.opacity(dragging ? 1 : 0.48 + 0.47 * hover).setFill()
            for x in [4, 10] {
                for y in [13, 19, 25] {
                    NSBezierPath(ovalIn: NSRect(x: x - 1, y: y - 1, width: 2, height: 2)).fill()
                }
            }
        }
    }
}

private final class BlockCell: NSView {
    private let label: SettingsLabel
    private let icon = NSImageView(frame: NSRect(x: 14, y: 11, width: 18, height: 18))
    private let toggle: FanitoSwitch

    init(title: String, symbol: String, key: String, isOn: Bool) {
        label = SettingsLabel(title)
        toggle = FanitoSwitch(isOn: isOn) { UserDefaults.standard.set($0, forKey: key) }
        super.init(frame: NSRect(x: 0, y: 0, width: 300, height: 40))
        label.setFrameOrigin(NSPoint(x: 40 - label.alignmentRectInsets.left, y: bounds.midY - label.frame.height / 2))
        addSubview(label)
        icon.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        icon.symbolConfiguration = .init(pointSize: 13, weight: .regular)
        addSubview(icon)
        toggle.setAccessibilityLabel(title)
        toggle.setFrameOrigin(NSPoint(x: 286 - toggle.frame.width + 5, y: bounds.midY - toggle.frame.height / 2))
        addSubview(toggle)
        update(isOn: isOn)
    }

    required init?(coder: NSCoder) { nil }

    func update(isOn: Bool) {
        let color = FanitoSettingsTheme.primaryText.opacity(isOn ? 1 : 0.42)
        label.textColor = color
        icon.contentTintColor = isOn ? FanitoSettingsTheme.secondaryText : color
        toggle.state = isOn ? .on : .off
    }
}

private final class MenuBarPreview: NSView {
    private let strip: MenuBarStrip
    private let time = SettingsLabel("", weight: .medium)
    private var icons: [NSImageView] = []

    private let scroller = NSScrollView()
    var onSelect: ((MenuBarValue) -> Void)? {
        didSet { strip.onSelect = onSelect }
    }

    init(items: [MenuBarStrip.Item]) {
        strip = MenuBarStrip(items: items)
        super.init(frame: NSRect(x: 0, y: 0, width: 572, height: 42))
        strip.contentTintColor = FanitoSettingsTheme.primaryText
        scroller.drawsBackground = false
        scroller.documentView = strip
        addSubview(scroller)
        for symbol in ["magnifyingglass", "battery.100", "wifi"] {
            let icon = NSImageView()
            icon.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
            icon.symbolConfiguration = .init(pointSize: 13, weight: .regular)
            icon.contentTintColor = FanitoSettingsTheme.primaryText
            icon.sizeToFit()
            addSubview(icon)
            icons.append(icon)
        }
        time.font = .fanitoDigits(ofSize: 13, weight: .medium)
        addSubview(time)
        updateClock()
    }

    required init?(coder: NSCoder) { nil }

    func updateClock() {
        placeStrip()
    }

    func update(items: [MenuBarStrip.Item]) {
        let size = strip.frame.size
        strip.update(items: items)
        if size != strip.frame.size { placeStrip() }
    }

    private func placeStrip() {
        let locale = FanitoLocalization.currentLanguage.locale
        let now = Date.now
        time.stringValue = now.formatted(.dateTime.month().day().weekday(.abbreviated).hour().minute().locale(locale))
        time.sizeToFit()
        let room = bounds.width - strip.frame.width - 43
        if time.frame.width + icons.reduce(0, { $0 + $1.frame.width + 10 }) > room {
            time.stringValue = now.formatted(.dateTime.hour().minute().locale(locale))
            time.sizeToFit()
        }
        var x = bounds.width - 12
        for view in [time as NSView] + icons {
            view.isHidden = x - view.frame.width < strip.frame.width + 31
            if view.isHidden { continue }
            view.frame.origin = NSPoint(x: x - view.frame.width, y: bounds.midY - view.frame.height / 2)
            x = view.frame.minX - 10
        }
        let width = min(strip.frame.width, bounds.width - 26)
        scroller.frame = NSRect(x: max(13, x - 7 - width), y: bounds.midY - strip.frame.height / 2,
                                width: width, height: strip.frame.height)
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        FanitoSettingsTheme.primaryText.opacity(0.05).setFill()
        NSBezierPath(roundedRect: bounds.insetBy(dx: 0, dy: 6), xRadius: 8, yRadius: 8).fill()
        FanitoSettingsTheme.primaryText.opacity(0.2).setStroke()
        NSBezierPath(roundedRect: scroller.frame.insetBy(dx: -6.5, dy: -2.5), xRadius: 5, yRadius: 5).stroke()
    }
}

private final class DisplayStyleButton: SettingsButton {
    override var isFlipped: Bool { true }
    let option: MenuBarDisplayStyle
    private let strip: MenuBarStrip
    private var selected: Bool

    init(item: MenuBarStrip.Item, option: MenuBarDisplayStyle, selected: Bool, width: CGFloat) {
        self.option = option
        strip = MenuBarStrip(items: [item], playsFan: false)
        self.selected = selected
        super.init(option.title(for: item.metric),
                   font: .fanito(ofSize: 12, weight: selected ? .medium : .regular),
                   size: NSSize(width: width, height: 68), cornerRadius: 10)
        setAccessibilityLabel(title)
        setAccessibilitySelected(selected)
        strip.contentTintColor = FanitoSettingsTheme.primaryText
        addSubview(strip)
        update(item: item, selected: selected)
    }

    required init?(coder: NSCoder) { nil }

    func update(item: MenuBarStrip.Item, selected: Bool) {
        if self.selected != selected {
            self.selected = selected
            font = .fanito(ofSize: 12, weight: selected ? .medium : .regular)
            setAccessibilitySelected(selected)
            needsDisplay = true
        }
        strip.update(items: [item])
        strip.frame.size.width = min(bounds.width - 20, strip.image?.size.width ?? 0)
        strip.setFrameOrigin(NSPoint(x: (bounds.midX - strip.frame.width / 2).rounded(), y: 23 - strip.frame.height / 2))
    }

    override func draw(_ dirtyRect: NSRect) {
        let primary = FanitoSettingsTheme.primaryText
        drawBackground(FanitoSettingsTheme.background, radius: 10)
        let width: CGFloat = selected ? 1.5 : 0.5
        let card = NSBezierPath(roundedRect: bounds.insetBy(dx: width / 2, dy: width / 2), xRadius: 10, yRadius: 10)
        (selected ? primary.opacity(0.55) : FanitoSettingsTheme.border).setStroke()
        card.lineWidth = width
        card.stroke()
        primary.opacity(0.05).setFill()
        NSBezierPath(roundedRect: NSRect(x: 8, y: 10, width: bounds.width - 16, height: 26), xRadius: 6, yRadius: 6).fill()
        drawLabel(color: selected ? primary : FanitoSettingsTheme.secondaryText, offset: 18)
    }
}

/// 显示页的区块和提醒页的阈值都采用两列卡片。
final class SettingsGrid: SettingsSectionView {
    init(title: String, cells: [NSView], footer: String?, enabled: Bool = true) {
        super.init(title: title, card: GridCard(frame: .zero))
        card.alphaValue = enabled ? 1 : 0.45
        let rowHeight = cells.first?.frame.height ?? 0
        card.frame.size = NSSize(width: 600, height: CGFloat((cells.count + 1) / 2) * rowHeight)
        for (index, cell) in cells.enumerated() {
            cell.setFrameOrigin(NSPoint(x: CGFloat(index % 2) * 300, y: CGFloat(index / 2) * rowHeight))
            card.addSubview(cell)
        }
        setFooter(footer)
    }

    required init?(coder: NSCoder) { nil }

    private final class GridCard: SettingsCard {
        override func draw(_ dirtyRect: NSRect) {
            super.draw(dirtyRect)
            FanitoSettingsTheme.border.setFill()
            NSRect(x: bounds.midX, y: 0, width: 0.5, height: bounds.height).fill()
            for cell in subviews where cell.frame.minX == 0 && cell.frame.minY > 0 {
                NSRect(x: 0, y: cell.frame.minY, width: bounds.width, height: 0.5).fill()
            }
        }
    }
}
