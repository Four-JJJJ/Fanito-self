import AppKit

final class DisplaySettings: SettingsPage {
    private struct Preferences: Equatable {
        let shown: MenuBarValue
        let style: MenuBarDisplayStyle
        let fanValue: MenuBarFanValue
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
            shown = MenuBarValue(rawValue: defaults.string(forKey: PreferenceKey.menuBarValue) ?? "") ?? .fanSpeed
            style = MenuBarDisplayStyle(rawValue: defaults.string(forKey: PreferenceKey.menuBarStyle) ?? "") ?? .iconValue
            fanValue = MenuBarFanValue(rawValue: defaults.string(forKey: PreferenceKey.menuBarFanValue) ?? "") ?? .fastest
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
    private var showPicker: FanitoMenuPicker?
    private var fanPicker: FanitoMenuPicker?
    private var fanRow: FanitoSideRow?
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
        let language = FanitoLocalization.currentLanguage
        func item(_ style: MenuBarDisplayStyle) -> MenuBarStrip.Item {
            MenuBarStrip.Item(settings.shown, style: style, fanValue: settings.fanValue, monitor: monitor, language: language)
        }

        if let preview, let menu = menuSection, let fanRow, let blocks, let previous = preferences, previous.order == settings.order {
            preview.update(item: item(settings.style))
            for tile in tiles { tile.update(item: item(tile.option), selected: tile.option == settings.style) }
            guard previous != settings else { return }
            preferences = settings
            showPicker?.updateSelection(MenuBarValue.allCases.firstIndex(of: settings.shown))
            fanPicker?.updateSelection(MenuBarFanValue.allCases.firstIndex(of: settings.fanValue))
            blocks.updateCount(settings.count)
            for (id, cell) in zip(settings.order, cells) { cell.update(isOn: settings.visible.contains(id)) }
            sectionCells?.temperature.update(isOn: settings.showsTemperature)
            sectionCells?.processes.update(isOn: settings.showsProcesses)
            if (previous.shown == .fanSpeed) != (settings.shown == .fanSpeed) {
                let show = settings.shown == .fanSpeed
                fanRow.isHidden = false
                updateLayout(animation: FanitoMotion.disclosure) {
                    setFanRow(fanRow, in: menu, visible: show)
                } completion: { [weak self] in
                    fanRow.isHidden = self?.preferences?.shown != .fanSpeed
                }
            }
            return
        }
        preferences = settings
        let preview = MenuBarPreview(item: item(settings.style))
        self.preview = preview
        let show = FanitoLocalization.string("Show")
        let picker = FanitoMenuPicker(
            title: show, selection: settings.shown, options: MenuBarValue.allCases.map { ($0, $0.title(language: language)) }
        ) { defaults.set($0.rawValue, forKey: PreferenceKey.menuBarValue) }
        showPicker = picker
        let fans = FanitoLocalization.string("With several fans")
        let fanPicker = FanitoMenuPicker(
            title: fans, selection: settings.fanValue,
            options: MenuBarFanValue.allCases.map { ($0, $0.title(language: language)) }
        ) { defaults.set($0.rawValue, forKey: PreferenceKey.menuBarFanValue) }
        self.fanPicker = fanPicker
        let fanRow = FanitoSideRow(fans, control: fanPicker)
        self.fanRow = fanRow
        let styleTitle = SettingsLabel(FanitoLocalization.string("Display style"))
        let styles = NSView(frame: NSRect(x: 0, y: 0, width: 572, height: 6 + 68 + 10 + styleTitle.frame.height))
        styleTitle.setFrameOrigin(NSPoint(x: -styleTitle.alignmentRectInsets.left, y: 84))
        styles.addSubview(styleTitle)
        tiles = MenuBarDisplayStyle.allCases.enumerated().map { index, option in
            let tile = DisplayStyleButton(item: item(option), selected: option == settings.style)
            tile.setFrameOrigin(NSPoint(x: CGFloat(index) * (tile.frame.width + 8), y: 6))
            styles.addSubview(tile)
            return tile
        }
        let menu = FanitoFormSection(
            title: FanitoLocalization.string("Menu bar"), rows: [preview, FanitoSideRow(show, control: picker), fanRow, styles],
            footer: FanitoLocalization.string("The fan icon spins with the real fan speed and stays still when the fans stop.")
        )
        menuSection = menu
        if settings.shown != .fanSpeed {
            fanRow.isHidden = true
            setFanRow(fanRow, in: menu, visible: false)
        }
        let temperature = BlockCell(title: FanitoLocalization.string("Temperature"), symbol: "thermometer.medium",
                                    key: PreferenceKey.showTemperature, isOn: settings.showsTemperature)
        let processes = BlockCell(title: FanitoLocalization.string("Top CPU Apps"), symbol: "list.number",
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

    private func setFanRow(_ row: NSView, in section: FanitoFormSection, visible: Bool) {
        FanitoMotion.applyDisclosure(row, shown: visible)
        section.layoutRows(hiding: visible ? nil : row)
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

    init(item: MenuBarStrip.Item) {
        strip = MenuBarStrip(item: item)
        super.init(frame: NSRect(x: 0, y: 0, width: 572, height: 42))
        strip.contentTintColor = FanitoSettingsTheme.primaryText
        addSubview(strip)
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
        time.stringValue = Date.now.formatted(
            .dateTime.month().day().weekday(.abbreviated).hour().minute().locale(FanitoLocalization.currentLanguage.locale)
        )
        time.sizeToFit()
        var x = bounds.width - 12
        for view in [time as NSView] + icons {
            view.setFrameOrigin(NSPoint(x: x - view.frame.width, y: bounds.midY - view.frame.height / 2))
            x = view.frame.minX - 14
        }
        placeStrip()
    }

    func update(item: MenuBarStrip.Item) {
        let width = strip.frame.width
        strip.update(item: item)
        if width != strip.frame.width { placeStrip() }
    }

    private func placeStrip() {
        strip.setFrameOrigin(NSPoint(x: (icons.last?.frame.minX ?? 0) - 21 - strip.frame.width, y: 13))
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        FanitoSettingsTheme.primaryText.opacity(0.05).setFill()
        NSBezierPath(roundedRect: bounds.insetBy(dx: 0, dy: 6), xRadius: 8, yRadius: 8).fill()
        FanitoSettingsTheme.primaryText.opacity(0.2).setStroke()
        NSBezierPath(roundedRect: strip.frame.insetBy(dx: -6.5, dy: -2.5), xRadius: 5, yRadius: 5).stroke()
    }
}

private final class DisplayStyleButton: SettingsButton {
    override var isFlipped: Bool { true }
    let option: MenuBarDisplayStyle
    private let strip: MenuBarStrip
    private var selected: Bool

    init(item: MenuBarStrip.Item, selected: Bool) {
        option = item.style
        strip = MenuBarStrip(item: item, playsFan: false)
        self.selected = selected
        super.init(option.title(language: FanitoLocalization.currentLanguage),
                   font: .fanito(ofSize: 12, weight: selected ? .medium : .regular),
                   size: NSSize(width: (572 - 16) / 3, height: 68), cornerRadius: 10)
        setAccessibilityLabel(title)
        setAccessibilitySelected(selected)
        onPress = { [option] in UserDefaults.standard.set(option.rawValue, forKey: PreferenceKey.menuBarStyle) }
        strip.contentTintColor = FanitoSettingsTheme.primaryText
        addSubview(strip)
        update(item: item, selected: selected)
    }

    required init?(coder: NSCoder) { nil }

    func update(item: MenuBarStrip.Item, selected: Bool) {
        if selected != self.selected {
            self.selected = selected
            font = .fanito(ofSize: 12, weight: selected ? .medium : .regular)
            setAccessibilitySelected(selected)
            needsDisplay = true
        }
        strip.update(item: item)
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
        drawLabel(color: selected ? primary : FanitoSettingsTheme.secondaryText,
                  symbol: nil, trailing: false, offset: 18)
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
        label.setFrameOrigin(NSPoint(x: 596 - label.frame.width + label.alignmentRectInsets.right, y: 0))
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
