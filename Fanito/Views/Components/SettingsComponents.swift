import AppKit
import SwiftUI

enum FanitoSettingsTheme {
    static let background = adaptive(light: 0xF4F4F3, dark: 0x1F1F21, lightHighContrast: 0xFFFFFF, darkHighContrast: 0x121214)
    static let surface = adaptive(light: 0xEDEDEB, dark: 0x272729, lightHighContrast: 0xEAEAE8, darkHighContrast: 0x222224)
    static let border = adaptive(light: 0xDADAD8, dark: 0x37373A, lightHighContrast: 0x6A6A6E, darkHighContrast: 0xA8A8AC)
    static let separator = adaptive(light: 0xE4E4E2, dark: 0x303033, lightHighContrast: 0x8A8A8E, darkHighContrast: 0x8A8A8E)
    static let controlFill = adaptive(light: 0xE0E0DD, dark: 0x3A3A3E, lightHighContrast: 0xD8D8D5, darkHighContrast: 0x3A3A3E)
    static let primaryText = adaptive(light: 0x1D1D1F, dark: 0xF2F2F4, lightHighContrast: 0x000000, darkHighContrast: 0xFFFFFF)
    static let secondaryText = adaptive(light: 0x616166, dark: 0xA8A8AD, lightHighContrast: 0x3E3E42, darkHighContrast: 0xD4D4D8)
    /// 浮在卡片上的小框（曲线编辑框、读数气泡），比卡片亮一档
    static let popover = adaptive(light: 0xF7F7F6, dark: 0x323235, lightHighContrast: 0xFFFFFF, darkHighContrast: 0x2E2E31)
    static let controlProminent = adaptive(light: 0xD2D2CF, dark: 0x4A4A4F, lightHighContrast: 0xC4C4C0, darkHighContrast: 0x56565B)
    static let actionText = adaptive(light: 0xFFFFFF, dark: 0xFFFFFF, lightHighContrast: 0xFFFFFF, darkHighContrast: 0x000000)
    static let disabledText = adaptive(light: 0x505055, dark: 0xB4B4B9, lightHighContrast: 0x2E2E32, darkHighContrast: 0xDCDCE0)
    static let disabledSurface = adaptive(light: 0xE6E6E4, dark: 0x2F2F32, lightHighContrast: 0xE0E0DE, darkHighContrast: 0x2C2C2F)
    static let error = adaptive(light: 0xB4232A, dark: 0xFF7B72, lightHighContrast: 0x7A141A, darkHighContrast: 0xFFA39C)
    static let accent = NSColor.controlAccentColor
    static let focus = NSColor.keyboardFocusIndicatorColor

    private static func adaptive(
        light: UInt32, dark: UInt32, lightHighContrast: UInt32, darkHighContrast: UInt32
    ) -> NSColor {
        NSColor(name: nil) { appearance in
            let match = appearance.bestMatch(from: [
                .aqua, .darkAqua, .accessibilityHighContrastAqua, .accessibilityHighContrastDarkAqua
            ])
            let hex: UInt32 = switch match {
            case .darkAqua: dark
            case .accessibilityHighContrastAqua: lightHighContrast
            case .accessibilityHighContrastDarkAqua: darkHighContrast
            default: light
            }
            return NSColor(
                srgbRed: CGFloat((hex >> 16) & 0xFF) / 255,
                green: CGFloat((hex >> 8) & 0xFF) / 255,
                blue: CGFloat(hex & 0xFF) / 255,
                alpha: 1
            )
        }
    }
}

final class SettingsLabel: NSTextField {
    init(_ text: String, size: CGFloat = 13, weight: NSFont.Weight = .regular,
         color: NSColor = FanitoSettingsTheme.primaryText, width: CGFloat? = nil) {
        super.init(frame: .zero)
        isBezeled = false
        drawsBackground = false
        isEditable = false
        isSelectable = false
        font = .fanito(ofSize: size, weight: weight)
        textColor = color
        stringValue = text
        if let width {
            lineBreakMode = .byWordWrapping
            maximumNumberOfLines = 0
            preferredMaxLayoutWidth = width
            frame.size = NSSize(width: width, height: ceil(fittingSize.height))
        } else {
            usesSingleLineMode = true
            sizeToFit()
        }
    }

    required init?(coder: NSCoder) { nil }
}

class SettingsCard: NSView {
    override var isFlipped: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.25, dy: 0.25), xRadius: 10, yRadius: 10)
        FanitoSettingsTheme.surface.setFill()
        path.fill()
        FanitoSettingsTheme.border.setStroke()
        path.lineWidth = 0.5
        path.stroke()
    }
}

class SettingsSectionView: NSView {
    override var isFlipped: Bool { true }
    let card: SettingsCard
    private var note: SettingsLabel?
    private(set) var targetHeight: CGFloat = 0

    init(title: String?, card: SettingsCard) {
        self.card = card
        super.init(frame: NSRect(x: 0, y: 0, width: 600, height: 0))
        if let title {
            let header = SettingsLabel(title, size: 12, weight: .semibold, color: FanitoSettingsTheme.secondaryText)
            // 卡片外的标题和说明都和卡片里的文字左对齐
            header.frame.origin.x = 14 - header.alignmentRectInsets.left
            addSubview(header)
            card.frame.origin.y = header.frame.maxY + 8
        }
        addSubview(card)
    }

    required init?(coder: NSCoder) { nil }

    func setFooter(_ text: String?, color: NSColor = FanitoSettingsTheme.secondaryText) {
        if note?.stringValue != text {
            let old = note
            note = text.map { SettingsLabel($0, size: 12, color: color, width: 572) }
            if let note {
                note.frame.origin = NSPoint(x: 14 - note.alignmentRectInsets.left, y: card.frame.maxY + 8)
                addSubview(note)
            }
            if window?.isVisible == true, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
                note?.alphaValue = 0
                NSAnimationContext.animate(FanitoMotion.standard) {
                    old?.alphaValue = 0
                    note?.alphaValue = 1
                } completion: {
                    old?.removeFromSuperview()
                }
            } else {
                old?.removeFromSuperview()
            }
        }
        layoutFooter(cardHeight: card.frame.height)
    }

    func layoutFooter(cardHeight: CGFloat) {
        // AppKit 弹簧动画期间 frame 仍是中间值，后续区块必须按最终高度排版。
        let bottom = card.frame.minY + cardHeight
        note?.frame.origin.y = bottom + 8
        targetHeight = bottom + (note.map { $0.frame.height + 8 } ?? 0)
        frame.size.height = targetHeight
    }
}

final class FanitoFormSection: SettingsSectionView {
    private let rows: [NSView]
    private var dividers: [NSBox] = []

    init(title: String? = nil, rows: [NSView], footer: String? = nil,
         footerColor: NSColor = FanitoSettingsTheme.secondaryText) {
        self.rows = rows
        super.init(title: title, card: SettingsCard(frame: .zero))
        for (index, row) in rows.enumerated() {
            if index > 0 {
                let divider = NSBox(frame: NSRect(x: 14, y: 0, width: 572, height: 0.5))
                divider.boxType = .custom
                divider.borderWidth = 0
                divider.fillColor = FanitoSettingsTheme.border
                card.addSubview(divider)
                dividers.append(divider)
            }
            card.addSubview(row)
        }
        layoutRows()
        setFooter(footer, color: footerColor)
    }

    required init?(coder: NSCoder) { nil }

    func layoutRows(hiding hiddenRow: NSView? = nil) {
        var offset: CGFloat = 0
        for (index, row) in rows.enumerated() {
            let visible = row !== hiddenRow
            if index > 0 {
                let divider = dividers[index - 1]
                divider.alphaValue = visible ? 1 : 0
                divider.frame.origin.y = offset
                if visible { offset += 0.5 }
            }
            let height = max(28, row.frame.height)
            row.frame.origin = NSPoint(x: 14, y: offset + 8 + (height - row.frame.height) / 2)
            if visible { offset += height + 16 }
        }
        card.frame.size = NSSize(width: 600, height: offset)
        layoutFooter(cardHeight: offset)
    }
}

final class FanitoSideRow: NSView {
    override var isFlipped: Bool { true }

    init(_ title: String, detail: String? = nil, control: NSView) {
        super.init(frame: NSRect(x: 0, y: 0, width: 572, height: 0))
        let available = bounds.width - control.frame.width - 12
        let label = SettingsLabel(title, width: available)
        let note = detail.map { SettingsLabel($0, size: 11, color: FanitoSettingsTheme.secondaryText, width: available) }
        let textHeight = label.frame.height + (note.map { $0.frame.height + 2 } ?? 0)
        frame.size.height = max(control.frame.height, textHeight)
        label.frame.origin = NSPoint(x: -label.alignmentRectInsets.left, y: (bounds.height - textHeight) / 2)
        addSubview(label)
        if let note {
            note.frame.origin = NSPoint(x: -note.alignmentRectInsets.left, y: label.frame.maxY + 2)
            addSubview(note)
        }
        // 系统开关自带透明边距，下拉的小圆底离胶囊右缘 2pt，都按可见右边缘对齐。
        let inset: CGFloat = control is FanitoSwitch ? 5 : (control is FanitoMenuPicker ? 2 : 0)
        control.frame.origin = NSPoint(x: bounds.width - control.frame.width + inset, y: (bounds.height - control.frame.height) / 2)
        control.setAccessibilityLabel(title)
        addSubview(control)
    }

    required init?(coder: NSCoder) { nil }
}

final class FanitoSwitch: NSSwitch {
    private let onChange: (Bool) -> Void
    private var hovered = false

    init(isOn: Bool, action: @escaping (Bool) -> Void) {
        onChange = action
        super.init(frame: .zero)
        controlSize = .small
        state = isOn ? .on : .off
        target = self
        self.action = #selector(changed)
        sizeToFit()
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.activeInKeyWindow, .inVisibleRect, .mouseEnteredAndExited], owner: self))
    }

    required init?(coder: NSCoder) { nil }

    @objc private func changed() { onChange(state == .on) }

    override func resetCursorRects() {
        if isEnabled { addCursorRect(bounds, cursor: .pointingHand) }
    }

    override func mouseEntered(with event: NSEvent) { hovered = true; needsDisplay = true }
    override func mouseExited(with event: NSEvent) { hovered = false; needsDisplay = true }

    override func draw(_ dirtyRect: NSRect) {
        if hovered && isEnabled {
            FanitoSettingsTheme.primaryText.withAlphaComponent(0.08).setFill()
            NSBezierPath(roundedRect: bounds, xRadius: bounds.height / 2, yRadius: bounds.height / 2).fill()
        }
        super.draw(dirtyRect)
    }
}

class SettingsButton: FanitoButton {
    struct FlatStyle {
        let prominent, compact, destructive: Bool
        let symbol: String?
    }

    var onPress: (() -> Void)?
    private let cornerRadius: CGFloat
    private let hoverOpacity: Double
    private let flatStyle: FlatStyle?
    private let isMenu: Bool
    private lazy var face = NSHostingView(rootView: label)

    init(_ title: String, font: NSFont, size: NSSize, cornerRadius: CGFloat = 4, hoverOpacity: Double = 0.06,
         flatStyle: FlatStyle? = nil, isMenu: Bool = false, faceInsetY: CGFloat = 0) {
        self.cornerRadius = cornerRadius
        self.hoverOpacity = hoverOpacity
        self.flatStyle = flatStyle
        self.isMenu = isMenu
        super.init(frame: NSRect(origin: .zero, size: size))
        self.title = title
        self.font = font
        isBordered = false
        focusRingType = .none
        target = self
        action = #selector(pressed)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.activeInKeyWindow, .inVisibleRect, .mouseEnteredAndExited], owner: self))
        installFace(face)
        face.frame = bounds.insetBy(dx: 0, dy: faceInsetY)
    }

    required init?(coder: NSCoder) { nil }

    @objc private func pressed() { onPress?() }

    override func resetCursorRects() {
        if isEnabled { addCursorRect(bounds, cursor: .pointingHand) }
    }

    override func becomeFirstResponder() -> Bool { needsLayout = true; return super.becomeFirstResponder() }
    override func resignFirstResponder() -> Bool { needsLayout = true; return super.resignFirstResponder() }

    override func layout() {
        super.layout()
        face.rootView = label
    }

    private var label: SettingsButtonLabel {
        SettingsButtonLabel(flat: flatStyle, menu: isMenu, title: title, font: font!,
                            cornerRadius: cornerRadius, hoverOpacity: hoverOpacity, enabled: isEnabled,
                            hovered: hovered && isEnabled, pressed: isHighlighted && isEnabled,
                            focused: window?.firstResponder === self && isEnabled)
    }

    func drawBackground(_ fill: NSColor, radius: CGFloat) {
        fill.setFill()
        NSBezierPath(roundedRect: bounds, xRadius: radius, yRadius: radius).fill()
    }

    func drawLabel(color: NSColor, offset: CGFloat = 0) {
        guard let font else { return }
        let attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color]
        let textSize = (title as NSString).size(withAttributes: attributes)
        let origin = NSPoint(x: (bounds.width - textSize.width) / 2, y: bounds.midY + offset - textSize.height / 2)
        (title as NSString).draw(at: origin, withAttributes: attributes)
    }
}

final class FanitoFlatButton: SettingsButton {
    init(_ title: String, prominent: Bool = false, compact: Bool = false, destructive: Bool = false,
         symbol: String? = nil, action: @escaping () -> Void) {
        let style = FlatStyle(prominent: prominent, compact: compact, destructive: destructive, symbol: symbol)
        let font = NSFont.fanito(ofSize: compact ? 11 : 13, weight: prominent ? .semibold : .medium)
        let width = ceil((title as NSString).size(withAttributes: [.font: font]).width) + 28 + (symbol == nil ? 0 : 21)
        super.init(title, font: font, size: compact ? NSSize(width: 22, height: 22) : NSSize(width: width, height: 28),
                   cornerRadius: compact ? 6 : 7, flatStyle: style)
        onPress = action
    }

    required init?(coder: NSCoder) { nil }
}

private struct SettingsButtonLabel: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let flat: SettingsButton.FlatStyle?
    let menu: Bool
    let title: String
    let font: NSFont
    let cornerRadius: CGFloat
    let hoverOpacity: Double
    let enabled, hovered, pressed, focused: Bool

    var body: some View {
        let theme = FanitoSettingsTheme.self
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: menu ? .circular : .continuous)
        let highlight = shape.fill(Color(nsColor: theme.primaryText).opacity(pressed ? 0.12 : hovered ? hoverOpacity : 0))
        ZStack {
            if menu {
                // 下拉：悬停时整块垫上胶囊底，平时只在箭头后面垫小圆底
                highlight
                HStack(spacing: 0) {
                    Text(verbatim: title).font(Font(font)).lineLimit(1)
                    Spacer(minLength: 0)
                    FanitoChevronBadge(badgeOpacity: hovered || pressed ? 0 : FanitoChevronBadge.restingOpacity)
                }
                .padding(.leading, 10)
                .padding(.trailing, 2)
                .foregroundStyle(Color(nsColor: enabled ? theme.primaryText : theme.disabledText))
            } else {
                if let flat {
                    let bg = flat.prominent ? theme.controlProminent : theme.controlFill
                    let ink = flat.destructive ? theme.error : theme.primaryText
                    shape.fill(Color(nsColor: enabled ? bg : theme.disabledSurface))
                    HStack(spacing: 4) {
                        if let symbol = flat.symbol {
                            Image(systemName: symbol).font(.system(size: flat.compact ? 11 : 13, weight: .semibold))
                        }
                        if !title.isEmpty { Text(verbatim: title).font(Font(font)).lineLimit(1) }
                    }
                    .foregroundStyle(Color(nsColor: enabled ? ink : theme.disabledText))
                }
                highlight
            }
            shape.strokeBorder(focused ? Color(nsColor: theme.focus) : .clear, lineWidth: 2)
        }
        .offset(y: flat != nil && pressed && !reduceMotion ? 1 : 0)
        .animation(reduceMotion ? nil : FanitoMotion.press, value: pressed)
        .animation(reduceMotion ? nil : .easeOut(duration: flat == nil ? 0.12 : 0.16), value: hovered)
        .accessibilityHidden(true)
    }
}

final class FanitoMenuPicker: SettingsButton {
    private let choices = NSMenu()
    private var selectedIndex: Int
    private let choose: (Int) -> Void

    init<Value: Equatable>(title: String, selection: Value, options: [(Value, String)], action: @escaping (Value) -> Void) {
        selectedIndex = options.firstIndex { $0.0 == selection } ?? -1
        choose = { action(options[$0].0) }
        let current = options.first { $0.0 == selection }?.1 ?? ""
        let font = NSFont.fanito(ofSize: 13, weight: .regular)
        super.init(current, font: font, size: NSSize(width: Self.width(of: current, font: font), height: 24),
                   cornerRadius: 12, isMenu: true)
        setAccessibilityLabel(title)
        setAccessibilityValue(current)
        setAccessibilityRole(.popUpButton)
        for (index, option) in options.enumerated() {
            let item = choices.addItem(withTitle: option.1, action: #selector(selectItem(_:)), keyEquivalent: "")
            item.target = self
            item.tag = index
            item.state = index == selectedIndex ? .on : .off
        }
        onPress = { [weak self] in
            guard let self else { return }
            let selected = choices.items.first { $0.tag == self.selectedIndex }
            // 菜单里选中项的文字和按钮上的文字对齐（文字左边距 10，菜单项文字缩进约 17.5）
            choices.popUp(positioning: selected, at: NSPoint(x: -7.5, y: bounds.midY), in: self)
        }
    }

    required init?(coder: NSCoder) { nil }

    /// 左边距 10 + 文字 + 间距 12 + 小圆底 20 + 右边距 2
    private static func width(of title: String, font: NSFont) -> CGFloat {
        ceil((title as NSString).size(withAttributes: [.font: font]).width) + 44
    }

    @objc private func selectItem(_ item: NSMenuItem) {
        guard item.tag != selectedIndex else { return }
        updateSelection(item.tag)
        choose(item.tag)
    }

    func updateSelection(_ index: Int?) {
        let next = index ?? -1
        guard selectedIndex != next, let font else { return }
        selectedIndex = next
        for option in choices.items { option.state = option.tag == next ? .on : .off }
        title = choices.item(withTag: next)?.title ?? ""
        setAccessibilityValue(title)
        let width = Self.width(of: title, font: font)
        frame = NSRect(x: frame.maxX - width, y: frame.minY, width: width, height: frame.height)
        // 宽度不变时 frame 不会触发重排，文字由外观层绘制，要主动刷新
        needsLayout = true
    }
}

/// 下拉和步进器共用的上下箭头：20pt 小圆底，箭头 10.5pt 半粗。
struct FanitoChevronBadge: View {
    static let restingOpacity = 0.08
    var badgeOpacity: Double
    /// 步进器悬停时压暗另一半箭头，亮着的那一半就是要按的方向：1 压暗上箭头，-1 压暗下箭头
    var dimmedHalf = 0

    var body: some View {
        let chevrons = Image(systemName: "chevron.up.chevron.down").font(.system(size: 10.5, weight: .semibold))
        ZStack {
            Circle().fill(Color(nsColor: FanitoSettingsTheme.primaryText).opacity(badgeOpacity))
            if dimmedHalf == 0 {
                chevrons
            } else {
                chevrons.mask(Self.half(top: dimmedHalf != 1))
                chevrons.foregroundStyle(Color(nsColor: FanitoSettingsTheme.secondaryText))
                    .mask(Self.half(top: dimmedHalf == 1))
            }
        }
        .frame(width: 20, height: 20)
    }

    private static func half(top: Bool) -> some View {
        VStack(spacing: 0) {
            top ? Color.black : Color.clear
            top ? Color.clear : Color.black
        }
    }
}

/// 步进器：和下拉同款的小圆底箭头，上半圆加一档、下半圆减一档，按住连续步进。
final class FanitoStepper: NSView {
    var onStep: ((Int) -> Void)?
    var isEnabled = true {
        didSet {
            guard isEnabled != oldValue else { return }
            setAccessibilityEnabled(isEnabled)
            window?.invalidateCursorRects(for: self)
            updateFace()
        }
    }
    private var hoveredStep = 0
    private var pressedStep = 0
    private lazy var face = NSHostingView(rootView: FanitoStepperFace(enabled: true, hoveredStep: 0, pressedStep: 0))
    override var isFlipped: Bool { true }

    /// 点击区域可以比 20pt 的圆底大，圆底始终居中
    init(size: NSSize = NSSize(width: 22, height: 22)) {
        super.init(frame: NSRect(origin: .zero, size: size))
        face.sizingOptions = []
        face.frame = bounds
        face.autoresizingMask = [.width, .height]
        face.setAccessibilityElement(false)
        addSubview(face)
        setAccessibilityElement(true)
        setAccessibilityRole(.incrementor)
        addTrackingArea(NSTrackingArea(
            rect: .zero, options: [.activeInKeyWindow, .inVisibleRect, .mouseEnteredAndExited, .mouseMoved], owner: self
        ))
    }

    required init?(coder: NSCoder) { nil }

    override func hitTest(_ point: NSPoint) -> NSView? {
        super.hitTest(point) == nil ? nil : self
    }

    override func resetCursorRects() {
        if isEnabled { addCursorRect(bounds, cursor: .pointingHand) }
    }

    override func accessibilityPerformIncrement() -> Bool { step(1) }
    override func accessibilityPerformDecrement() -> Bool { step(-1) }

    private func step(_ direction: Int) -> Bool {
        guard isEnabled else { return false }
        onStep?(direction)
        return true
    }

    private func stepDirection(at point: NSPoint) -> Int { point.y < bounds.midY ? 1 : -1 }

    override func mouseEntered(with event: NSEvent) { hover(event) }
    override func mouseMoved(with event: NSEvent) { hover(event) }
    override func mouseExited(with event: NSEvent) {
        hoveredStep = 0
        updateFace()
    }

    private func hover(_ event: NSEvent) {
        let next = stepDirection(at: convert(event.locationInWindow, from: nil))
        guard next != hoveredStep else { return }
        hoveredStep = next
        updateFace()
    }

    override func mouseDown(with event: NSEvent) {
        guard isEnabled else { return }
        let direction = stepDirection(at: convert(event.locationInWindow, from: nil))
        hoveredStep = direction
        pressedStep = direction
        updateFace()
        onStep?(direction)
        NSEvent.startPeriodicEvents(afterDelay: 0.4, withPeriod: 0.08)
        defer {
            NSEvent.stopPeriodicEvents()
            pressedStep = 0
            updateFace()
        }
        while let next = window?.nextEvent(matching: [.leftMouseUp, .leftMouseDragged, .periodic]) {
            switch next.type {
            case .leftMouseUp:
                return
            case .leftMouseDragged:
                // 拖出这一半就暂停连续步进，拖回来接着走
                let point = convert(next.locationInWindow, from: nil)
                let inside = bounds.contains(point)
                hoveredStep = inside ? stepDirection(at: point) : 0
                pressedStep = inside && hoveredStep == direction ? direction : 0
                updateFace()
            case .periodic:
                if pressedStep != 0, isEnabled { onStep?(direction) }
            default:
                break
            }
        }
    }

    private func updateFace() {
        face.rootView = FanitoStepperFace(enabled: isEnabled, hoveredStep: isEnabled ? hoveredStep : 0, pressedStep: pressedStep)
    }
}

private struct FanitoStepperFace: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let enabled: Bool
    let hoveredStep, pressedStep: Int

    var body: some View {
        let theme = FanitoSettingsTheme.self
        let opacity = !enabled ? 0.04 : pressedStep != 0 ? 0.2 : hoveredStep != 0 ? 0.14 : FanitoChevronBadge.restingOpacity
        FanitoChevronBadge(badgeOpacity: opacity, dimmedHalf: -hoveredStep)
            .foregroundStyle(Color(nsColor: enabled ? theme.primaryText : theme.disabledText).opacity(enabled ? 1 : 0.5))
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: hoveredStep)
            .animation(reduceMotion ? nil : FanitoMotion.press, value: pressedStep)
            .accessibilityHidden(true)
    }
}
