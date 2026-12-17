import AppKit

/// 每行四格；保留旧版本已建的多个自定义预设。
final class FanPresetSection: NSView {
    override var isFlipped: Bool { true }
    private var buttons: [FanPresetTile] = []

    init(presets: [FanPreset], editing: CoolingPresetID, page: FanSettings) {
        super.init(frame: .zero)
        let canCreate = presets.filter { !$0.isBuiltIn }.count < CustomPresetRules.maximumCount
        var y: CGFloat = 0
        let width: CGFloat = (600 - 3 * 6) / 4
        let count = presets.count + (canCreate ? 1 : 0)
        for start in stride(from: 0, to: count, by: 4) {
            let row = (start..<min(start + 4, count)).map { index in
                let preset = index < presets.count ? presets[index] : nil
                return FanPresetTile(preset: preset, editing: preset?.id == editing, page: page)
            }
            let height: CGFloat = row.contains { $0.needsTwoLines(width: width) } ? 70 : 54
            for (column, button) in row.enumerated() {
                button.frame = NSRect(x: CGFloat(column) * (width + 6), y: y, width: width, height: height)
                addSubview(button)
                buttons.append(button)
            }
            y += height + 6
        }
        setFrameSize(NSSize(width: 600, height: max(0, y - 6)))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func update(_ presets: [FanPreset]) {
        for (button, preset) in zip(buttons, presets) where button.preset != preset {
            button.preset = preset
        }
    }
}

private final class FanPresetTile: SettingsButton {
    override var isFlipped: Bool { true }
    private let editing: Bool
    var preset: FanPreset? {
        didSet {
            updateAccessibility()
            needsDisplay = true
        }
    }

    init(preset: FanPreset?, editing: Bool, page: FanSettings) {
        self.preset = preset
        self.editing = editing
        super.init("", font: titleFont, size: .zero, cornerRadius: 10, hoverOpacity: preset == nil ? 0.08 : 0.05)
        onPress = { [weak page, weak self] in page?.editPreset(self?.preset?.id) }
        if let preset { menu = page.presetMenu(for: preset.id) }
        updateAccessibility()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private func updateAccessibility() {
        setAccessibilityLabel(preset?.title ?? FanitoLocalization.string("New preset"))
        setAccessibilitySelected(editing)
        let value = preset?.isRunning == true ? FanitoLocalization.string("Running") : nil
        setAccessibilityValue(value)
        toolTip = preset == nil ? FanitoLocalization.string("New preset") : value
    }

    private let titleFont = NSFont.fanito(ofSize: 13, weight: .semibold)

    func needsTwoLines(width: CGFloat) -> Bool {
        guard let preset else { return false }
        return (preset.title as NSString).size(withAttributes: [.font: titleFont]).width > width - (preset.isRunning ? 34 : 22)
    }

    override func draw(_ dirtyRect: NSRect) {
        let theme = FanitoSettingsTheme.self
        let shape = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 10, yRadius: 10)
        if let preset {
            (editing ? theme.controlFill : theme.surface).setFill()
            shape.fill()
            if !editing {
                theme.border.setStroke()
                shape.lineWidth = 0.5
                shape.stroke()
            }
            if preset.isRunning {
                theme.accent.setFill()
                NSBezierPath(ovalIn: NSRect(x: bounds.width - 14, y: 15, width: 6, height: 6)).fill()
            }
            let height: CGFloat = needsTwoLines(width: bounds.width) ? 33 : 17
            let rect = NSRect(x: 8, y: 9, width: bounds.width - (preset.isRunning ? 34 : 22), height: height)
            (preset.title as NSString).draw(
                with: rect, options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine],
                attributes: [.font: titleFont, .foregroundColor: theme.primaryText]
            )
            let summary = FanitoLocalization.format(
                "Max %d%% · from %d°", Int(preset.curve.peakPercent.rounded()),
                TemperatureUnit.current.rounded(preset.curve.startCelsius ?? FanCurveProfile.minimumCelsius)
            ) as NSString
            let font = NSFont.fanitoDigits(ofSize: 11, weight: .regular)
            let scale = max(0.85, min(1, (bounds.width - 16) / summary.size(withAttributes: [.font: font]).width))
            summary.draw(at: NSPoint(x: 8, y: rect.maxY + 3), withAttributes: [
                .font: NSFont.fanitoDigits(ofSize: 11 * scale, weight: .regular),
                .foregroundColor: theme.secondaryText
            ])
        } else {
            theme.primaryText.opacity(0.22).setStroke()
            shape.setLineDash([4, 3], count: 2, phase: 0)
            shape.stroke()
            let plus = NSBezierPath()
            plus.move(to: CGPoint(x: bounds.midX - 5, y: bounds.midY))
            plus.line(to: CGPoint(x: bounds.midX + 5, y: bounds.midY))
            plus.move(to: CGPoint(x: bounds.midX, y: bounds.midY - 5))
            plus.line(to: CGPoint(x: bounds.midX, y: bounds.midY + 5))
            plus.lineWidth = 1.5
            plus.lineCapStyle = .round
            theme.secondaryText.setStroke()
            plus.stroke()
        }
    }
}
