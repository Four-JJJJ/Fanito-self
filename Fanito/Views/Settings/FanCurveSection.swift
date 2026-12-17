import AppKit
import SwiftUI

/// 一个编辑器只绑定一个预设，刷新采样时保留文本编辑器和拖动现场。
/// 头部是温度来源和实时读数，下面是曲线；选中控制点时在它旁边浮出编辑框。
@MainActor
final class FanCurveSection: NSObject {
    let section: FanitoFormSection
    private let controller: FanController
    private let presetID: CoolingPresetID
    private let alertCelsius: Double?
    private(set) var selectedPointID: UUID?
    /// 编辑框上次贴的是哪个点
    private var pinnedPointID: UUID?
    private let canvas: FanCurveCanvas
    private let editor: FanPointEditor
    private let header: NSView
    private let sourceTitle = SettingsLabel(
        FanitoLocalization.string("Temperature source"), color: FanitoSettingsTheme.secondaryText
    )
    private var picker: FanitoMenuPicker?
    private let reading = SettingsLabel("")
    private var readingText = NSAttributedString()
    private let more = FanitoFlatButton("", compact: true, symbol: "ellipsis") {}
    private let menu: NSMenu
    private let resetItem: NSMenuItem
    private let aggregationPicker: FanitoMenuPicker
    private var curve: FanCurveProfile? { controller.curve(for: presetID) }
    var isEditingValue: Bool { editor.isEditing }
    var isDragging: Bool { canvas.isDragging }
    var afterDrag: (() -> Void)?

    init(controller: FanController, presetID: CoolingPresetID, selected: UUID?,
         sources: [(FanCurveSensor, String)], alertCelsius: Double?, unit: TemperatureUnit, menu: NSMenu?) {
        self.controller = controller
        self.presetID = presetID
        self.selectedPointID = selected
        self.alertCelsius = alertCelsius
        let canvas = FanCurveCanvas(frame: NSRect(x: 0, y: 0, width: 572, height: 260), unit: unit)
        let editor = FanPointEditor(unit: unit)
        let header = FlippedView(frame: NSRect(x: 0, y: 0, width: 572, height: 24))
        let chart = FlippedView(frame: canvas.frame)
        chart.addSubview(canvas)
        chart.addSubview(editor)
        self.canvas = canvas
        self.editor = editor
        self.header = header
        let aggregationTitle = FanitoLocalization.string("Temperature aggregation")
        aggregationPicker = FanitoMenuPicker(
            title: aggregationTitle, selection: controller.curve(for: presetID)?.aggregation,
            options: FanAggregation.allCases.map {
                (Optional($0), FanitoLocalization.string($0 == .average ? "Average" : "Hottest"))
            }
        ) { [weak controller, weak canvas] choice in
            guard let choice, canvas?.window?.makeFirstResponder(nil) != false,
                  let controller, var next = controller.curve(for: presetID) else { return }
            next.aggregation = choice
            controller.updateCurve(next, for: presetID)
        }
        section = FanitoFormSection(
            rows: [header, FanitoSideRow(aggregationTitle, control: aggregationPicker), chart],
            footer: FanitoLocalization.string("0% is the fan's minimum speed.")
        )
        // ⋯ 菜单：恢复默认在最上面，自定义预设的重命名、删除接在后面
        self.menu = menu ?? NSMenu()
        resetItem = NSMenuItem(
            title: FanitoLocalization.string("Reset to Default"), action: #selector(FanCurveSection.resetCurve), keyEquivalent: ""
        )
        super.init()
        resetItem.target = self
        self.menu.autoenablesItems = false
        self.menu.insertItem(resetItem, at: 0)
        if self.menu.numberOfItems > 1 { self.menu.insertItem(.separator(), at: 1) }

        more.toolTip = FanitoLocalization.string("More")
        more.setAccessibilityLabel(more.toolTip)
        more.onPress = { [weak self] in self?.showMenu() }
        header.addSubview(sourceTitle)
        header.addSubview(reading)
        header.addSubview(more)
        updateSources(sources)

        canvas.overlay = editor
        canvas.rpmText = { [weak self] in self?.rpmText(forPercent: $0) }
        canvas.onSelect = { [weak self] id in
            self?.selectedPointID = id
            self?.refresh()
        }
        canvas.onChange = { [weak self] id, celsius, percent in
            self?.commit(id, celsius: celsius, percent: percent)
            self?.afterDrag?()
            self?.afterDrag = nil
        }
        canvas.onAdd = { [weak self] celsius, percent in
            self?.insert { $0.insertingPoint(atCelsius: celsius, percent: percent) }
        }
        canvas.onInsert = { [weak self] id in
            self?.insert { $0.insertingPoint(after: id) }
        }
        canvas.onRemove = { [weak self] in self?.removePoint($0) }
        editor.temperature.onCommit = { [weak self] in self?.commit($0, celsius: $1) }
        editor.speed.onCommit = { [weak self] in self?.commit($0, percent: $1) }
        editor.remove.onPress = { [weak self] in
            guard let self, let selectedPointID else { return }
            removePoint(selectedPointID)
        }
        editor.temperature.onCancel = { [weak self] in self?.closeEditor() }
        editor.speed.onCancel = { [weak self] in self?.closeEditor() }
        editor.onPointerExit = { [weak self] in self?.placeEditor() }
    }

    func updateSources(_ sources: [(FanCurveSensor, String)]) {
        guard let sensor = curve?.sensor else { return }
        picker?.removeFromSuperview()
        let picker = FanitoMenuPicker(
            title: FanitoLocalization.string("Temperature source"), selection: sensor, options: sources
        ) { [weak self] sensor in
            guard let self, canvas.window?.makeFirstResponder(nil) != false, var next = curve else { return }
            // 下拉换了文字会按右边缘重排，这里靠左摆回标题后面
            layoutHeader()
            next.sensor = sensor
            controller.updateCurve(next, for: presetID)
        }
        header.addSubview(picker)
        self.picker = picker
        layoutHeader()
    }

    private func layoutHeader() {
        sourceTitle.frame.origin = NSPoint(
            x: -sourceTitle.alignmentRectInsets.left, y: (header.bounds.height - sourceTitle.frame.height) / 2
        )
        // 下拉自带 10pt 左边距，和标题文字之间一共留 14pt
        picker?.setFrameOrigin(NSPoint(x: sourceTitle.frame.maxX + 4, y: 0))
        more.setFrameOrigin(NSPoint(x: header.bounds.width - more.frame.width, y: 1))
        let left = (picker?.frame.maxX ?? sourceTitle.frame.maxX) + 16
        reading.frame = NSRect(x: left, y: 4, width: max(0, more.frame.minX - 10 - left), height: 16)
        showReading()
    }

    /// 读数靠右贴着 ⋯，放不下先把字缩小一点（最多到 80%），还放不下再截断。
    private func showReading() {
        let measured = readingText.size().width
        let scale = measured > reading.bounds.width ? max(0.8, reading.bounds.width / measured) : 1
        let text = NSMutableAttributedString(attributedString: readingText)
        let all = NSRange(location: 0, length: text.length)
        if scale < 1 {
            text.enumerateAttribute(.font, in: all) { value, range, _ in
                guard let font = value as? NSFont,
                      let smaller = NSFont(descriptor: font.fontDescriptor, size: font.pointSize * scale) else { return }
                text.addAttribute(.font, value: smaller, range: range)
            }
        }
        let style = NSMutableParagraphStyle()
        style.alignment = .right
        style.lineBreakMode = .byTruncatingTail
        text.addAttribute(.paragraphStyle, value: style, range: all)
        reading.attributedStringValue = text
    }

    func refresh() {
        guard let curve else { return }
        aggregationPicker.updateSelection(FanAggregation.allCases.firstIndex(of: curve.aggregation))
        let points = curve.points
        if let selectedPointID, !points.contains(where: { $0.id == selectedPointID }) { self.selectedPointID = nil }
        let live = liveState(curve)
        canvas.update(points: points, selected: selectedPointID, live: live.marker, alertCelsius: alertCelsius)
        if !live.text.isEqual(to: readingText) {
            readingText = live.text
            showReading()
        }
        if let index = points.firstIndex(where: { $0.id == selectedPointID }) {
            let point = points[index]
            let range = FanCurveEditing.celsiusRange(in: points, at: index)
            editor.update(point, celsius: Int(range.lowerBound)...Int(range.upperBound),
                          rpm: rpmText(forPercent: point.percent) ?? "—", canRemove: curve.removingPoint(point.id) != nil)
        }
        placeEditor()
    }

    /// 编辑框只跟着选中的点；拖动时先藏起来，松手后再出来。
    private func placeEditor() {
        guard let selectedPointID, !canvas.isDragging, let anchor = canvas.location(of: selectedPointID) else {
            editor.isHidden = true
            return
        }
        // 鼠标在框里（连点步进器、点输入框）时框不跟着点挪，免得下一下点到别处；移出去再贴回点上
        if !editor.isHidden, editor.hasPointer, pinnedPointID == selectedPointID { return }
        editor.pin(at: anchor, within: canvas.bounds)
        pinnedPointID = selectedPointID
        guard editor.isHidden else { return }
        editor.isHidden = false
        // 刚选中时淡入；之后跟着刷新挪位置不再闪
        if editor.window?.isVisible == true, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            editor.alphaValue = 0
            NSAnimationContext.animate(FanitoMotion.press) { editor.alphaValue = 1 }
        }
    }

    private func rpmText(forPercent percent: Double) -> String? {
        FanCurveEditing.rpmText(forPercent: percent, fans: controller.fans).map { FanitoLocalization.format("About %@", $0) }
    }

    /// 头部读数和图上的「现在」标记。运行中的预设显示风扇实际在跑的百分比，
    /// 还在追曲线时说明要升 / 降到多少；其余预设显示按曲线的预估。
    private func liveState(_ curve: FanCurveProfile) -> (marker: FanCurveCanvas.LiveMarker?, text: NSAttributedString) {
        let theme = FanitoSettingsTheme.self
        let text = NSMutableAttributedString()
        let regular = NSFont.fanitoDigits(ofSize: 12, weight: .regular)
        func append(_ string: String, color: NSColor? = nil, font: NSFont? = nil) {
            text.append(NSAttributedString(string: string, attributes: [
                .font: font ?? regular, .foregroundColor: color ?? theme.secondaryText
            ]))
        }
        /// 数字用主色，一眼先看到温度和百分比
        func appendReading(_ string: String) {
            let start = text.length
            append(string)
            let range = NSRange(location: start, length: text.length - start)
            let numbers = try? NSRegularExpression(pattern: "\\d+[°%]?")
            numbers?.enumerateMatches(in: text.string, range: range) { match, _, _ in
                guard let match else { return }
                text.addAttributes([
                    .foregroundColor: theme.primaryText, .font: NSFont.fanitoDigits(ofSize: 12, weight: .medium)
                ], range: match.range)
            }
        }
        func degrees(_ celsius: Double) -> Int { canvas.unit.rounded(celsius) }

        guard controller.phase == .controlled, controller.activeMode == .preset(presetID),
              let actual = controller.confirmedPercent else {
            guard let now = controller.outputPercent(for: presetID) else { return (nil, text) }
            let base = FanitoLocalization.format("Now %d° → %d%%", degrees(now.celsius), Int(now.percent.rounded()))
            appendReading(FanitoLocalization.format("Planned · %@", base))
            return (FanCurveCanvas.LiveMarker(celsius: now.celsius, actual: nil, target: now.percent), text)
        }
        guard let celsius = controller.controlTemperature else { return (nil, text) }
        // 按控制器同一套逐步调速（滞后、步长、死区）一直推到停下，停下的值和现在不同才算「还在追」
        let goal = FanCurveControlTarget.settledPercent(
            profile: curve, temperature: celsius, from: actual, overheating: controller.isOverheating(for: presetID)
        )
        let moving = Int(goal.rounded()) != Int(actual.rounded())
        append("●  ", color: theme.accent, font: .systemFont(ofSize: 8))
        appendReading(FanitoLocalization.format("Now %d° · Confirmed %d%%", degrees(celsius), Int(actual.rounded())))
        if moving {
            append(" · ")
            append(FanitoLocalization.format("Planned %d%%", Int(goal.rounded())), color: theme.accent)
        }
        return (FanCurveCanvas.LiveMarker(celsius: celsius, actual: actual, target: moving ? goal : nil), text)
    }

    private func commit(_ id: UUID, celsius: Double? = nil, percent: Double? = nil) {
        guard let curve, let point = curve.points.first(where: { $0.id == id }) else { return }
        let next = FanCurveEditing.replacing(id, celsius: celsius ?? point.celsius, percent: percent ?? point.percent, in: curve)
        controller.updateCurve(next, for: presetID)
        refresh()
    }

    /// 先提交校验后的值，才能按新邻点插值。
    private func insert(_ edit: (FanCurveProfile) -> FanCurveProfile?) {
        guard !canvas.isDragging, canvas.window?.makeFirstResponder(canvas) != false,
              let curve, let next = edit(curve) else { return }
        let existing = Set(curve.points.map(\.id))
        controller.updateCurve(next, for: presetID)
        selectedPointID = self.curve?.points.first { !existing.contains($0.id) }?.id
        refresh()
        afterDrag?()
        afterDrag = nil
    }

    private func closeEditor() {
        canvas.window?.makeFirstResponder(canvas)
        selectedPointID = nil
        refresh()
    }

    private func removePoint(_ id: UUID) {
        canvas.window?.makeFirstResponder(canvas)
        guard let next = curve?.removingPoint(id) else { return }
        // 删掉选中的点就收起编辑框，不跳到别的点
        if selectedPointID == id { selectedPointID = nil }
        controller.updateCurve(next, for: presetID)
        refresh()
    }

    private func showMenu() {
        resetItem.isEnabled = !controller.hasFactoryCurve(presetID)
        menu.popUp(positioning: nil, at: NSPoint(x: more.frame.minX, y: more.frame.maxY + 4), in: header)
    }

    @objc private func resetCurve() {
        canvas.window?.makeFirstResponder(nil)
        controller.resetToFactory(presetID)
        refresh()
    }
}

private final class FlippedView: NSView {
    override var isFlipped: Bool { true }
}

/// 浮在选中控制点旁边的小框：温度 → 转速、删除，下面一行是约合转速。
private final class FanPointEditor: NSView {
    override var isFlipped: Bool { true }
    let temperature: FanPointValueField
    let speed = FanPointValueField(title: FanitoLocalization.string("Speed"))
    let remove = FanitoFlatButton("", compact: true, symbol: "trash") {}
    private let arrow = SettingsLabel("→", size: 12, color: FanitoSettingsTheme.secondaryText)
    private let rpm = SettingsLabel("", size: 11, color: FanitoSettingsTheme.secondaryText)
    /// 框本身；frame 四周多留阴影的边距，上下再各留一个尖角的高度
    private var box = CGRect.zero
    private var caretX: CGFloat = 0
    private var caretOnTop = false
    private static let caret = CGSize(width: 12, height: 6)
    private static let margin: CGFloat = 12
    var isEditing: Bool { temperature.isEditing || speed.isEditing }
    private(set) var hasPointer = false
    var onPointerExit: (() -> Void)?

    init(unit: TemperatureUnit) {
        temperature = FanPointValueField(title: FanitoLocalization.string("Temp"), temperatureUnit: unit)
        super.init(frame: .zero)
        isHidden = true
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self))
        remove.toolTip = FanitoLocalization.string("Remove this control point")
        remove.setAccessibilityLabel(remove.toolTip)
        let left = Self.margin + 10, top = Self.margin + Self.caret.height + 8
        temperature.setFrameOrigin(NSPoint(x: left, y: top))
        arrow.setFrameOrigin(NSPoint(x: temperature.frame.maxX + 6, y: top + (22 - arrow.frame.height) / 2))
        speed.setFrameOrigin(NSPoint(x: arrow.frame.maxX + 6, y: top))
        remove.setFrameOrigin(NSPoint(x: speed.frame.maxX + 10, y: top))
        rpm.setFrameOrigin(NSPoint(x: left, y: top + 26))
        for view in [temperature, arrow, speed, remove, rpm] as [NSView] { addSubview(view) }
    }

    required init?(coder: NSCoder) { nil }

    func update(_ point: FanCurvePoint, celsius range: ClosedRange<Int>, rpm text: String, canRemove: Bool) {
        temperature.update(point.id, value: Int(point.celsius.rounded()), range: range)
        speed.update(point.id, value: Int(point.percent.rounded()), range: 0...100)
        if rpm.stringValue != text {
            rpm.stringValue = text
            rpm.sizeToFit()
        }
        remove.isEnabled = canRemove
    }

    /// 贴到控制点旁边：上方放得下就放上方，不然放下方；左右不出 `limits`，尖角始终指着点。
    func pin(at anchor: CGPoint, within limits: CGRect) {
        let caret = Self.caret.height, margin = Self.margin
        let width = ceil(max(remove.frame.maxX + 8, rpm.frame.maxX + 10) - margin)
        let height = ceil(rpm.frame.maxY + 7 - margin - caret)
        // 尖角的尖离点中心 13pt，正好落在选中圈外面
        let gap = 13 + caret
        let above = anchor.y - gap - height >= limits.minY
        let x = min(max(anchor.x - width / 2, limits.minX), limits.maxX - width)
        let y = above ? anchor.y - gap - height : anchor.y + gap
        frame = CGRect(x: x - margin, y: y - caret - margin, width: width + margin * 2, height: height + (caret + margin) * 2)
        box = CGRect(x: margin, y: margin + caret, width: width, height: height)
        caretOnTop = !above
        caretX = min(max(anchor.x - frame.minX, box.minX + 16), box.maxX - 16)
        needsDisplay = true
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        // 阴影边距和尖角不拦点击
        box.contains(convert(point, from: superview)) ? super.hitTest(point) : nil
    }

    // 点在框里的空白处到此为止，免得被曲线当成点空白把框收起来
    override func mouseDown(with event: NSEvent) {}

    override func mouseEntered(with event: NSEvent) { hasPointer = true }

    override func mouseExited(with event: NSEvent) {
        hasPointer = false
        onPointerExit?()
    }

    override func draw(_ dirtyRect: NSRect) {
        let r = box.insetBy(dx: 0.25, dy: 0.25)
        let radius: CGFloat = 9, half = Self.caret.width / 2, tip = Self.caret.height
        let path = NSBezierPath()
        path.move(to: CGPoint(x: r.minX + radius, y: r.minY))
        if caretOnTop {
            path.line(to: CGPoint(x: caretX - half, y: r.minY))
            path.line(to: CGPoint(x: caretX, y: r.minY - tip))
            path.line(to: CGPoint(x: caretX + half, y: r.minY))
        }
        path.appendArc(from: CGPoint(x: r.maxX, y: r.minY), to: CGPoint(x: r.maxX, y: r.maxY), radius: radius)
        path.appendArc(from: CGPoint(x: r.maxX, y: r.maxY), to: CGPoint(x: r.minX, y: r.maxY), radius: radius)
        if !caretOnTop {
            path.line(to: CGPoint(x: caretX + half, y: r.maxY))
            path.line(to: CGPoint(x: caretX, y: r.maxY + tip))
            path.line(to: CGPoint(x: caretX - half, y: r.maxY))
        }
        path.appendArc(from: CGPoint(x: r.minX, y: r.maxY), to: CGPoint(x: r.minX, y: r.minY), radius: radius)
        path.appendArc(from: CGPoint(x: r.minX, y: r.minY), to: CGPoint(x: r.maxX, y: r.minY), radius: radius)
        path.close()
        NSGraphicsContext.saveGraphicsState()
        let shadow = NSShadow()
        shadow.shadowColor = NSColor.black.withAlphaComponent(0.22)
        shadow.shadowBlurRadius = 8
        // NSShadow 的偏移不跟着翻转坐标走，正值才是往下
        shadow.shadowOffset = NSSize(width: 0, height: 3)
        shadow.set()
        FanitoSettingsTheme.popover.setFill()
        path.fill()
        NSGraphicsContext.restoreGraphicsState()
        FanitoSettingsTheme.border.setStroke()
        path.lineWidth = 0.5
        path.stroke()
    }
}

private final class FanPointValueField: NSView, NSTextFieldDelegate {
    var onCommit: ((UUID, Double) -> Void)?
    var onCancel: (() -> Void)?
    private let temperatureUnit: TemperatureUnit?
    private let input = NSTextField()
    private let stepper = FanitoStepper()
    private var id: UUID?
    private var value = 0
    private var range = 0...100
    private let fill: NSRect
    var isEditing: Bool { input.currentEditor() != nil }

    /// 单位写在框里就够分清温度和转速，标题只给读屏用
    init(title: String, temperatureUnit: TemperatureUnit? = nil) {
        self.temperatureUnit = temperatureUnit
        let unit = temperatureUnit?.symbol ?? "%"
        let accessibleTitle = temperatureUnit == nil ? title : title + " " + unit
        let suffix = SettingsLabel(unit, size: 12, color: FanitoSettingsTheme.secondaryText)
        fill = NSRect(x: 0, y: 0, width: 37 + suffix.frame.width, height: 22)
        super.init(frame: NSRect(x: 0, y: 0, width: fill.maxX + 3 + 22, height: 22))
        input.isBezeled = false
        input.drawsBackground = false
        input.alignment = .right
        input.textColor = FanitoSettingsTheme.primaryText
        input.font = .fanitoDigits(ofSize: 12, weight: .regular)
        input.frame = NSRect(x: fill.minX + 3, y: 3, width: 29, height: 16)
        input.delegate = self
        input.setAccessibilityLabel(accessibleTitle)
        addSubview(input)
        suffix.setFrameOrigin(NSPoint(x: fill.minX + 31, y: (22 - suffix.frame.height) / 2))
        addSubview(suffix)
        // 小圆底离输入框 4pt，看起来是同一个控件
        stepper.setFrameOrigin(NSPoint(x: fill.maxX + 3, y: (22 - stepper.frame.height) / 2))
        stepper.onStep = { [weak self] in self?.commit(delta: $0) }
        stepper.setAccessibilityLabel(accessibleTitle)
        addSubview(stepper)
    }

    required init?(coder: NSCoder) { nil }

    override func draw(_ dirtyRect: NSRect) {
        // 浮框比卡片亮，输入框用半透明的墨色才分得出来
        FanitoSettingsTheme.primaryText.opacity(0.08).setFill()
        NSBezierPath(roundedRect: fill, xRadius: 6, yRadius: 6).fill()
    }

    func update(_ id: UUID, value: Int, range: ClosedRange<Int>) {
        self.range = range
        guard self.id != id || self.value != value else { return }
        self.id = id
        self.value = value
        input.stringValue = String(displayed(value))
        stepper.setAccessibilityValue(displayed(value))
    }

    private func displayed(_ value: Int) -> Int {
        temperatureUnit?.rounded(Double(value)) ?? value
    }

    func controlTextDidEndEditing(_ obj: Notification) { commit(delta: 0) }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        guard commandSelector == #selector(NSResponder.cancelOperation(_:)) else { return false }
        // Esc：丢掉没按回车的输入，收起编辑框
        textView.string = String(displayed(value))
        onCancel?()
        return true
    }

    private func commit(delta: Int) {
        guard let id else { return }
        let editor = input.currentEditor()
        let typed = Int((editor?.string ?? input.stringValue).trimmingCharacters(in: .whitespaces)) ?? displayed(value)
        // 曲线只存整数摄氏度，华氏输入先吸附到可保存的点，再按曲线步进，避免连续点按时卡住。
        let bounded = min(max(typed, displayed(range.lowerBound)), displayed(range.upperBound))
        let base = temperatureUnit.map { Int($0.celsius(from: Double(bounded)).rounded()) } ?? bounded
        let next = min(max(base + delta, range.lowerBound), range.upperBound)
        let text = String(displayed(next))
        input.stringValue = text
        editor?.string = text
        if next != value { onCommit?(id, Double(next)) }
    }
}
