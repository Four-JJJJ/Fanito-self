import AppKit

final class DisplaySettings: SettingsPage {
    private struct Preferences: Equatable {
        let menu: MenuBarPreferences
        let order: [SystemBlockID]
        let visible: Set<SystemBlockID>
        /// 面板里的温度图和 CPU 占用排行，没存过时显示
        let showsTemperature: Bool
        let showsProcesses: Bool

        /// 温度和 CPU 占用排行跟系统区块在同一张卡片里，一起计数
        var count: String {
            let shown = visible.count + (showsTemperature ? 1 : 0) + (showsProcesses ? 1 : 0)
            return FanitoLocalization.format("Showing %d of %d", shown, order.count + 2)
        }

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
    private var tiles: [DisplayStyleButton] = []
    private var clock: Timer?
    private var menuSection: FanitoFormSection?
    private let list = MenuMetricList(frame: NSRect(x: 0, y: 0, width: 572, height: 0))
    private let menuCount = SettingsLabel("", size: 12, color: FanitoSettingsTheme.secondaryText)
    private let dragHint = SettingsLabel(FanitoLocalization.string("Drag to reorder"), size: 11,
                                         color: FanitoSettingsTheme.secondaryText)
    private var expanded = false
    private var opened: MenuBarValue?
    private var blocks: SettingsGrid?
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
    }

    override func refresh() {
        refresh(defaults: .standard)
    }

    func refresh(defaults: UserDefaults) {
        let settings = Preferences(defaults: defaults)
        let items = MenuBarStrip.Item.visible(settings.menu, monitor: monitor)
        if let previous = preferences, previous.order == settings.order, let preview, let blocks {
            preview.update(items: items)
            preferences = settings
            if previous.menu != settings.menu {
                layoutMetrics(settings.menu, defaults: defaults)
            } else if let opened {
                for tile in tiles {
                    tile.update(item: reading(opened, tile.option, settings.menu))
                }
            }
            guard previous != settings else { return }
            blocks.updateCount(settings.count)
            for (id, cell) in zip(settings.order, cells) { cell.update(isOn: settings.visible.contains(id)) }
            sectionCells?.temperature.update(isOn: settings.showsTemperature)
            sectionCells?.processes.update(isOn: settings.showsProcesses)
            return
        }
        preferences = settings
        let preview = MenuBarPreview(items: items)
        self.preview = preview
        preview.onSelect = { [weak self] metric in
            guard let self, let menu = preferences?.menu, menu.enabled.contains(metric),
                  expanded || menu.order.first == metric else { return }
            toggle(metric, defaults: defaults)
        }
        let menu = FanitoFormSection(title: FanitoLocalization.string("Menu bar"), rows: [preview, list])
        menu.addSubview(menuCount)
        let title = FanitoLocalization.string("Menu bar") as NSString
        dragHint.frame.origin = NSPoint(x: 24 + title.size(withAttributes: [.font: NSFont.fanito(ofSize: 12, weight: .semibold)]).width, y: 0)
        menu.addSubview(dragHint)
        menuSection = menu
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
            count: settings.count, cells: [temperature, processes] + cells,
            footer: FanitoLocalization.string("Same order as the panel. Drag blocks in the panel to rearrange them.")
        )
        self.blocks = blocks
        setSections([menu, blocks])
    }


    private func reading(_ metric: MenuBarValue, _ style: MenuBarDisplayStyle, _ menu: MenuBarPreferences) -> MenuBarStrip.Item {
        MenuBarStrip.Item(metric, style: style, fanValue: menu.fan, monitor: monitor,
                          language: FanitoLocalization.currentLanguage, settings: menu, preview: true)
    }

    private func toggle(_ metric: MenuBarValue, defaults: UserDefaults) {
        guard let menu = preferences?.menu else { return }
        opened = opened == metric ? nil : metric
        layoutMetrics(menu, defaults: defaults, animated: true)
    }

    private func layoutMetrics(_ menu: MenuBarPreferences, defaults: UserDefaults, animated: Bool = false) {
        guard let section = menuSection else { return }
        menuCount.stringValue = FanitoLocalization.format("Showing %d of %d", menu.enabled.count, menu.order.count)
        menuCount.sizeToFit()
        menuCount.frame.origin = NSPoint(x: 586 - menuCount.frame.width + menuCount.alignmentRectInsets.right, y: 0)
        dragHint.isHidden = !expanded
        list.subviews = []
        tiles = []
        var y: CGFloat = 0
        let language = FanitoLocalization.currentLanguage
        for metric in menu.order.prefix(expanded ? menu.order.count : 1) {
            let row = MenuMetricRow(metric, draggable: expanded, enabled: menu.enabled.contains(metric),
                                    open: opened == metric, defaults: defaults)
            row.onClick = { [weak self] in self?.toggle(metric, defaults: defaults) }
            row.onMove = { target in menu.move(metric, to: target, defaults: defaults) }
            row.frame.origin.y = y
            list.addSubview(row)
            y += row.frame.height
            if opened == metric {
                let left: CGFloat = expanded ? 50 : 26
                let width = (572 - left - 16) / 3
                let extra: CGFloat = metric == .network || metric == .disk ? 18 : 0
                var x = left
                for style in metric.styles {
                    let item = reading(metric, style, menu)
                    let tile = DisplayStyleButton(item: item, option: style, selected: menu.style(for: metric) == style,
                                                  width: width + (style == .both ? extra : -extra / 2))
                    tile.onPress = { defaults.set(style.rawValue, forKey: metric.styleKey) }
                    tile.frame.origin = NSPoint(x: x, y: y)
                    list.addSubview(tile)
                    tiles.append(tile)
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
                    list.addSubview(picker)
                    y += picker.frame.height + 8
                }
                y += 14
            }
            list.addSubview(divider(at: y))
        }
        let more = MenuDisclosureButton(expanded: expanded)
        more.onPress = { [weak self] in
            guard let self, let settings = preferences else { return }
            expanded.toggle()
            if opened != settings.menu.order.first { opened = nil }
            layoutMetrics(settings.menu, defaults: defaults, animated: true)
        }
        more.frame.origin.y = y + 3
        list.addSubview(more)
        list.frame.size.height = more.frame.maxY
        if section.superview == nil {
            section.layoutRows()
        } else {
            updateLayout(animated: animated, animation: FanitoMotion.disclosure) { section.layoutRows() }
        }
    }

    private func divider(at y: CGFloat) -> NSBox {
        let rule = NSBox(frame: NSRect(x: 0, y: y, width: 572, height: 0.5))
        rule.boxType = .custom
        rule.borderWidth = 0
        rule.fillColor = FanitoSettingsTheme.border
        return rule
    }
}

private final class MenuDisclosureButton: SettingsButton {
    init(expanded: Bool) {
        super.init(FanitoLocalization.string(expanded ? "Show less" : "Show more"),
                   font: .fanito(ofSize: 12, weight: .medium), size: NSSize(width: 572, height: 30))
        let label = SettingsLabel(title, size: 12, weight: .medium, color: FanitoSettingsTheme.secondaryText)
        label.frame.origin = NSPoint(x: bounds.midX - (label.frame.width + 16) / 2, y: bounds.midY - label.frame.height / 2)
        let arrow = NSImageView(frame: NSRect(x: label.frame.maxX + 5, y: bounds.midY - 6, width: 12, height: 12))
        arrow.image = NSImage(systemSymbolName: expanded ? "chevron.up" : "chevron.down", accessibilityDescription: nil)
        arrow.symbolConfiguration = .init(pointSize: 9, weight: .semibold)
        arrow.contentTintColor = FanitoSettingsTheme.secondaryText
        addSubview(label)
        addSubview(arrow)
    }

    required init?(coder: NSCoder) { nil }
}

private final class MenuMetricList: NSView {
    override var isFlipped: Bool { true }
}

private final class MenuMetricRow: NSView {
    let metric: MenuBarValue
    var onClick: (() -> Void)?
    var onMove: ((MenuBarValue) -> Void)?
    private let toggle: FanitoSwitch
    private let draggable: Bool
    private var start: NSPoint?
    private var hovered = false
    private var dragging = false
    private var insertion: CGFloat? { didSet { needsDisplay = true } }
    private weak var destination: MenuMetricRow?
    override var isFlipped: Bool { true }

    init(_ metric: MenuBarValue, draggable: Bool, enabled: Bool, open: Bool, defaults: UserDefaults) {
        self.metric = metric
        self.draggable = draggable
        toggle = FanitoSwitch(isOn: enabled) { defaults.set($0, forKey: metric.visibilityKey) }
        super.init(frame: NSRect(x: 0, y: 0, width: 572, height: 38))
        let title = metric.title(language: FanitoLocalization.currentLanguage)
        let tint = FanitoSettingsTheme.primaryText.opacity(enabled || open ? 1 : 0.45)
        let x: CGFloat = draggable ? 24 : 0
        let icon = NSImageView(frame: NSRect(x: x, y: 11, width: 16, height: 16))
        icon.image = metric == .fanSpeed ? MenuBarIcon.fanImage(side: 16)
            : NSImage(systemSymbolName: metric.symbol, accessibilityDescription: nil)
        if metric == .fanSpeed { icon.image?.isTemplate = true }
        icon.symbolConfiguration = .init(pointSize: 13, weight: .regular)
        icon.contentTintColor = enabled || open ? FanitoSettingsTheme.secondaryText : tint
        addSubview(icon)
        let label = SettingsLabel(title, weight: open ? .semibold : .regular, color: tint)
        label.frame.origin = NSPoint(x: x + 26 - label.alignmentRectInsets.left, y: 19 - label.frame.height / 2)
        addSubview(label)
        let arrow = NSImageView(frame: NSRect(x: 554, y: 10, width: 18, height: 18))
        arrow.image = NSImage(systemSymbolName: open ? "chevron.down" : "chevron.right", accessibilityDescription: nil)
        arrow.symbolConfiguration = .init(pointSize: 10, weight: .semibold)
        arrow.contentTintColor = FanitoSettingsTheme.secondaryText
        addSubview(arrow)
        toggle.setAccessibilityLabel(title)
        toggle.frame.origin = NSPoint(x: 541 - toggle.frame.width, y: 19 - toggle.frame.height / 2)
        addSubview(toggle)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.activeInKeyWindow, .mouseEnteredAndExited, .inVisibleRect],
                                       owner: self, userInfo: nil))
    }

    required init?(coder: NSCoder) { nil }

    override func resetCursorRects() {
        addCursorRect(visibleRect, cursor: .pointingHand)
        if draggable { addCursorRect(NSRect(x: 0, y: 0, width: 20, height: 38), cursor: .openHand) }
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let hit = super.hitTest(point) else { return nil }
        return hit.isDescendant(of: toggle) ? hit : self
    }

    override func mouseEntered(with event: NSEvent) { hovered = true; needsDisplay = true }
    override func mouseExited(with event: NSEvent) { hovered = false; needsDisplay = true }
    override func mouseDown(with event: NSEvent) { start = event.locationInWindow }

    override func mouseDragged(with event: NSEvent) {
        guard draggable, let start, let list = superview, dragging || abs(event.locationInWindow.y - start.y) > 3 else { return }
        dragging = true
        list.autoscroll(with: event)
        let point = list.convert(event.locationInWindow, from: nil)
        let rows = list.subviews.compactMap { $0 as? MenuMetricRow }
        destination?.insertion = nil
        destination = rows.last { $0.frame.minY <= point.y } ?? rows.first
        if let destination, destination !== self {
            destination.insertion = destination.frame.minY < frame.minY ? 0 : bounds.height - 2
        }
    }

    override func mouseUp(with event: NSEvent) {
        let target = destination
        destination?.insertion = nil
        destination = nil
        start = nil
        if dragging {
            dragging = false
            if let target, let list = superview, list.bounds.contains(list.convert(event.locationInWindow, from: nil)) {
                onMove?(target.metric)
            }
        } else if bounds.contains(convert(event.locationInWindow, from: nil)) {
            onClick?()
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        if hovered {
            FanitoSettingsTheme.primaryText.opacity(0.04).setFill()
            NSBezierPath(roundedRect: bounds, xRadius: 6, yRadius: 6).fill()
        }
        if draggable {
            FanitoSettingsTheme.secondaryText.opacity(hovered ? 0.95 : 0.48).setFill()
            for x in [4, 10] {
                for y in [13, 19, 25] {
                    NSBezierPath(ovalIn: NSRect(x: x - 1, y: y - 1, width: 2, height: 2)).fill()
                }
            }
        }
        if let insertion {
            NSColor.controlAccentColor.setFill()
            NSRect(x: 0, y: insertion, width: bounds.width, height: 2).fill()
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
        let width = strip.frame.width
        strip.update(items: items)
        if width != strip.frame.width { placeStrip() }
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
        scroller.frame = NSRect(x: max(13, x - 7 - width), y: 13, width: width, height: 16)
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
    private let selected: Bool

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
        update(item: item)
    }

    required init?(coder: NSCoder) { nil }

    func update(item: MenuBarStrip.Item) {
        strip.update(items: [item])
        strip.frame.size.width = min(bounds.width - 20, strip.image?.size.width ?? 0)
        strip.setFrameOrigin(NSPoint(x: (bounds.midX - strip.frame.width / 2).rounded(), y: 15))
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
    private var countLabel: SettingsLabel?

    init(title: String, count: String? = nil, cells: [NSView], footer: String?, enabled: Bool = true) {
        super.init(title: title, card: GridCard(frame: .zero))
        if let count {
            let label = SettingsLabel(count, size: 12, color: FanitoSettingsTheme.secondaryText)
            label.font = .fanitoDigits(ofSize: 12, weight: .regular)
            countLabel = label
            addSubview(label)
            updateCount(count)
        }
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

    func updateCount(_ count: String) {
        guard let label = countLabel else { return }
        label.stringValue = count
        label.sizeToFit()
        label.setFrameOrigin(NSPoint(x: 586 - label.frame.width + label.alignmentRectInsets.right, y: 0))
    }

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
