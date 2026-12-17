import AppKit

/// 一个编辑器只绑定一个预设，刷新采样时保留文本编辑器和拖动现场。
@MainActor
final class FanCurveSection {
    let section: FanitoFormSection
    private let controller: FanController
    private let presetID: CoolingPresetID
    private let alertCelsius: Double?
    private(set) var selectedPointID: UUID?
    private var inspectedCurve: FanCurveProfile?
    private var inspectedPointID: UUID?
    private let canvas: FanCurveCanvas
    private let sourceRow = NSView(frame: NSRect(x: 0, y: 0, width: 572, height: 22))
    private let reading = SettingsLabel("", size: 11, color: FanitoSettingsTheme.secondaryText)
    private let pointTitle = SettingsLabel("", weight: .semibold)
    private let rpm = SettingsLabel("", size: 11, color: FanitoSettingsTheme.secondaryText)
    private let reset: FanitoFlatButton
    private let temperature: FanPointValueField
    private let speed = FanPointValueField(title: FanitoLocalization.string("Speed"))
    private let plus = FanitoFlatButton("", compact: true, symbol: "plus") {}
    private let minus = FanitoFlatButton("", compact: true, symbol: "minus") {}
    private var curve: FanCurveProfile { controller.curve(for: presetID) }
    var isEditingValue: Bool { temperature.isEditing || speed.isEditing }
    var isDragging: Bool { canvas.isDragging }
    var afterDrag: (() -> Void)?

    init(controller: FanController, presetID: CoolingPresetID, selected: UUID?,
         sources: [(FanCurveSensor, String)], alertCelsius: Double?, unit: TemperatureUnit, menu: NSMenu?) {
        self.controller = controller
        self.presetID = presetID
        self.selectedPointID = selected
        self.alertCelsius = alertCelsius
        canvas = FanCurveCanvas(frame: NSRect(x: 0, y: 0, width: 572, height: 214), unit: unit)
        temperature = FanPointValueField(title: FanitoLocalization.string("Temp"), temperatureUnit: unit)
        let chart = NSView(frame: NSRect(x: 0, y: 0, width: 572, height: 250))
        chart.addSubview(canvas)
        reset = FanitoFlatButton(FanitoLocalization.string("Reset to Default")) { [weak chart] in
            chart?.window?.makeFirstResponder(nil)
            controller.resetToFactory(presetID)
        }
        reset.setFrameOrigin(NSPoint(x: 572 - reset.frame.width - (menu == nil ? 0 : 30), y: 222))
        chart.addSubview(reset)
        if let menu {
            let more = FanitoFlatButton("", compact: true, symbol: "ellipsis") { [weak chart] in
                menu.popUp(positioning: nil, at: NSPoint(x: 550, y: 225), in: chart)
            }
            more.toolTip = FanitoLocalization.string("More")
            more.setAccessibilityLabel(more.toolTip)
            more.setFrameOrigin(NSPoint(x: 550, y: 225))
            chart.addSubview(more)
        }
        reading.frame = NSRect(x: 0, y: 227, width: reset.frame.minX - 8, height: 17)
        chart.addSubview(reading)

        let inspector = NSView(frame: NSRect(x: 0, y: 0, width: 572, height: 28))
        pointTitle.font = .fanitoDigits(ofSize: 13, weight: .semibold)
        inspector.addSubview(pointTitle)
        inspector.addSubview(temperature)
        inspector.addSubview(speed)
        inspector.addSubview(rpm)
        plus.toolTip = FanitoLocalization.string("Add a control point after this one")
        minus.toolTip = FanitoLocalization.string("Remove this control point")
        for (index, button) in [plus, minus].enumerated() {
            button.setFrameOrigin(NSPoint(x: 522 + CGFloat(index) * 28, y: 3))
            button.setAccessibilityLabel(button.toolTip)
            inspector.addSubview(button)
        }

        var help = FanitoLocalization.string(
            "Drag a control point to adjust it. Select one and use the arrow keys to fine-tune. 0% is the fan's minimum speed."
        )
        if let alertCelsius, alertCelsius < FanCurveProfile.maximumCelsius {
            help += " " + FanitoLocalization.string("The red area is the CPU temperature alert.")
        }
        section = FanitoFormSection(rows: [chart, inspector, sourceRow], footer: help)
        updateSources(sources)

        canvas.onSelect = { [weak self] id in
            self?.selectedPointID = id
            self?.refresh()
        }
        canvas.onChange = { [weak self] id, celsius, percent in
            self?.commit(id, celsius: celsius, percent: percent)
            self?.afterDrag?()
            self?.afterDrag = nil
        }
        temperature.onCommit = { [weak self] in self?.commit($0, celsius: $1) }
        speed.onCommit = { [weak self] in self?.commit($0, percent: $1) }
        plus.onPress = { [weak self] in self?.addPoint() }
        minus.onPress = { [weak self] in self?.removePoint() }
    }

    func updateSources(_ sources: [(FanCurveSensor, String)]) {
        let source = FanitoLocalization.string("Temperature source")
        let picker = FanitoMenuPicker(title: source, selection: curve.sensor, options: sources) { [weak self] sensor in
            guard let self else { return }
            canvas.window?.makeFirstResponder(nil)
            var next = curve
            next.sensor = sensor
            controller.updateCurve(next, for: presetID)
        }
        sourceRow.subviews = [FanitoSideRow(source, control: picker)]
    }

    func refresh() {
        let curve = curve
        let points = curve.points
        let index = points.firstIndex { $0.id == selectedPointID } ?? 0
        let point = points[index]
        selectedPointID = point.id
        let live = liveReading
        canvas.update(points: points, selected: point.id, current: live.now, alertCelsius: alertCelsius)
        if reading.stringValue != (live.text.map { "●  " + $0 } ?? "") {
            let text = NSMutableAttributedString()
            if let value = live.text {
                text.append(NSAttributedString(string: "●  ", attributes: [
                    .font: NSFont.systemFont(ofSize: 8), .foregroundColor: FanitoSettingsTheme.accent
                ]))
                let font = fittingFont(for: value, width: reading.bounds.width - 14)
                text.append(NSAttributedString(string: value, attributes: [
                    .font: font, .foregroundColor: FanitoSettingsTheme.secondaryText
                ]))
            }
            reading.attributedStringValue = text
        }
        if inspectedCurve != curve || inspectedPointID != point.id {
            inspectedCurve = curve
            inspectedPointID = point.id
            reset.isEnabled = !controller.hasFactoryCurve(presetID)
            plus.isEnabled = curve.insertingPoint(after: point.id) != nil
            minus.isEnabled = curve.removingPoint(point.id) != nil
        }

        let title = FanitoLocalization.format("Point %d of %d", index + 1, points.count)
        if pointTitle.stringValue != title {
            pointTitle.stringValue = title
            pointTitle.sizeToFit()
            pointTitle.frame.origin.y = (28 - pointTitle.frame.height) / 2
            temperature.setFrameOrigin(NSPoint(x: pointTitle.frame.maxX + 14, y: 3))
            speed.setFrameOrigin(NSPoint(x: temperature.frame.maxX + 14, y: 3))
            rpm.frame = NSRect(x: speed.frame.maxX + 14, y: 6, width: 494 - speed.frame.maxX, height: 16)
        }
        let range = FanCurveEditing.celsiusRange(in: points, at: index)
        temperature.update(point.id, value: Int(point.celsius.rounded()), range: Int(range.lowerBound)...Int(range.upperBound))
        speed.update(point.id, value: Int(point.percent.rounded()), range: 0...100)
        let rpmText = FanCurveEditing.rpmText(forPercent: point.percent, fans: controller.fans)
            .map { FanitoLocalization.format("About %@", $0) } ?? "—"
        if rpm.stringValue != rpmText {
            rpm.font = fittingFont(for: rpmText, width: rpm.bounds.width - 4)
            rpm.stringValue = rpmText
        }
    }

    private func fittingFont(for text: String, width: CGFloat) -> NSFont {
        let font = NSFont.fanitoDigits(ofSize: 11, weight: .regular)
        let measured = (text as NSString).size(withAttributes: [.font: font]).width
        return .fanitoDigits(ofSize: 11 * max(0.8, min(1, width / measured)), weight: .regular)
    }

    /// 运行中的预设显示控制器实际下发的值，其余显示按曲线推算的预估。
    private var liveReading: (now: (celsius: Double, percent: Double)?, text: String?) {
        let running = controller.activeMode == .preset(presetID)
        let now: (celsius: Double, percent: Double)?
        let target: String?
        if running {
            guard let celsius = controller.controlTemperature, let percent = controller.curveOutputPercent else {
                return (nil, nil)
            }
            now = (celsius, percent)
            let values = controller.targetRPMs.compactMap { $0 }.map { String(Int($0.rounded())) }
            target = values.isEmpty ? nil : values.joined(separator: " · ") + " rpm"
        } else {
            now = controller.outputPercent(for: presetID)
            target = now.flatMap { FanCurveEditing.rpmText(forPercent: $0.percent, fans: controller.fans) }
        }
        let text = now.map { value in
            let base = FanitoLocalization.format("Now %d° → %d%%", Int(canvas.unit.display(value.celsius).rounded(.down)), Int(value.percent.rounded()))
                + (target.map { " · " + FanitoLocalization.format("Target %@", $0) } ?? "")
            return running ? base : FanitoLocalization.format("Estimated · %@", base)
        }
        return (now, text)
    }

    private func commit(_ id: UUID, celsius: Double? = nil, percent: Double? = nil) {
        let curve = curve
        guard let point = curve.points.first(where: { $0.id == id }) else { return }
        let next = FanCurveEditing.replacing(id, celsius: celsius ?? point.celsius, percent: percent ?? point.percent, in: curve)
        controller.updateCurve(next, for: presetID)
        refresh()
    }

    private func addPoint() {
        canvas.window?.makeFirstResponder(canvas)
        guard let selectedPointID, let next = curve.insertingPoint(after: selectedPointID) else { return }
        let oldIDs = Set(curve.points.map(\.id))
        controller.updateCurve(next, for: presetID)
        self.selectedPointID = next.points.first { !oldIDs.contains($0.id) }?.id
        refresh()
    }

    private func removePoint() {
        canvas.window?.makeFirstResponder(canvas)
        guard let selectedPointID, let next = curve.removingPoint(selectedPointID),
              let index = curve.points.firstIndex(where: { $0.id == selectedPointID }) else { return }
        self.selectedPointID = next.points[max(0, index - 1)].id
        controller.updateCurve(next, for: presetID)
        refresh()
    }
}

private final class FanPointValueField: NSView, NSTextFieldDelegate {
    var onCommit: ((UUID, Double) -> Void)?
    private let temperatureUnit: TemperatureUnit?
    private let input = NSTextField()
    private let stepper = FanPointStepper()
    private var id: UUID?
    private var value = 0
    private var range = 0...100
    private let fill: NSRect
    var isEditing: Bool { input.currentEditor() != nil }

    init(title: String, temperatureUnit: TemperatureUnit? = nil) {
        self.temperatureUnit = temperatureUnit
        let unit = temperatureUnit?.symbol ?? "%"
        let accessibleTitle = temperatureUnit == nil ? title : title + " " + unit
        let label = SettingsLabel(title, size: 12, color: FanitoSettingsTheme.secondaryText)
        let suffix = SettingsLabel(unit, size: 12, color: FanitoSettingsTheme.secondaryText)
        fill = NSRect(x: label.frame.width + 6, y: 0, width: 37 + suffix.frame.width, height: 22)
        super.init(frame: NSRect(x: 0, y: 0, width: fill.maxX + 18, height: 22))
        label.frame.origin.y = (22 - label.frame.height) / 2
        addSubview(label)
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
        stepper.controlSize = .mini
        stepper.sizeToFit()
        stepper.addTrackingArea(NSTrackingArea(
            rect: .zero, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: stepper
        ))
        stepper.setFrameOrigin(NSPoint(x: fill.maxX + 4, y: (22 - stepper.frame.height) / 2))
        stepper.minValue = -1
        stepper.maxValue = 1
        stepper.integerValue = 0
        stepper.valueWraps = false
        stepper.target = self
        stepper.action = #selector(step)
        stepper.setAccessibilityLabel(accessibleTitle)
        addSubview(stepper)
    }

    required init?(coder: NSCoder) { nil }

    override func draw(_ dirtyRect: NSRect) {
        FanitoSettingsTheme.controlFill.setFill()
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

    @objc private func step() {
        let delta = stepper.integerValue
        stepper.integerValue = 0
        commit(delta: delta)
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

private final class FanPointStepper: NSStepper {
    private var hovered = false
    override func resetCursorRects() { addCursorRect(bounds, cursor: .pointingHand) }
    override func mouseEntered(with event: NSEvent) { hovered = true; needsDisplay = true }
    override func mouseExited(with event: NSEvent) { hovered = false; needsDisplay = true }

    override func draw(_ dirtyRect: NSRect) {
        if hovered {
            FanitoSettingsTheme.primaryText.opacity(0.08).setFill()
            NSBezierPath(roundedRect: bounds, xRadius: 4, yRadius: 4).fill()
        }
        super.draw(dirtyRect)
    }
}
