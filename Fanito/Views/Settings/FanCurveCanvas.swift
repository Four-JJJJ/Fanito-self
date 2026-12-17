import AppKit

/// 曲线编辑的纯计算，画布和编辑行共用。
enum FanCurveEditing {
    /// 控制点温度的可调范围：夹在相邻点之间，调整不会改变顺序。
    static func celsiusRange(in points: [FanCurvePoint], at index: Int) -> ClosedRange<Double> {
        let lower = index > 0 ? points[index - 1].celsius + 1 : FanCurveProfile.minimumCelsius
        let upper = index < points.count - 1 ? points[index + 1].celsius - 1 : FanCurveProfile.maximumCelsius
        return lower...max(lower, upper)
    }

    /// 改一个控制点的温度和转速，其余不动。
    static func replacing(_ id: UUID, celsius: Double, percent: Double, in curve: FanCurveProfile) -> FanCurveProfile {
        var next = curve
        if let index = next.points.firstIndex(where: { $0.id == id }) {
            next.points[index].celsius = celsius
            next.points[index].percent = percent
        }
        return next
    }

    /// 拖动时的整数温度：可以越过相邻点，但不会和别的点同温；落在占用的温度上就顺着方向跳到最近的空位。
    static func freeCelsius(requested: Double, current: Double, occupied: [Double]) -> Double {
        let minimum = FanCurveProfile.minimumCelsius
        let maximum = FanCurveProfile.maximumCelsius
        let target = min(max(requested.rounded(), minimum), maximum)
        let taken = Set(occupied.map { $0.rounded() })
        guard taken.contains(target) else { return target }
        let direction: Double = requested >= current ? 1 : -1
        for step in 1...Int(maximum - minimum) {
            for sign in [direction, -direction] {
                let candidate = target + sign * Double(step)
                if candidate >= minimum, candidate <= maximum, !taken.contains(candidate) { return candidate }
            }
        }
        return min(max(current.rounded(), minimum), maximum)
    }

    /// 某个百分比下每个风扇的目标转速，如「2400 · 2600 rpm」；读不到转速范围时为 nil。
    static func rpmText(forPercent percent: Double, fans: [FanUsage]) -> String? {
        let values = fans.compactMap { fan -> Int? in
            guard let minimum = fan.minimumRPM, let maximum = fan.maximumRPM else { return nil }
            return Int(FanController.rpm(forPercent: percent, minimumRPM: minimum, maximumRPM: maximum).rounded())
        }
        guard !values.isEmpty else { return nil }
        return values.map(String.init).joined(separator: " · ") + " rpm"
    }
}

/// 可拖动的温度曲线图：横轴温度，纵轴转速百分比。
final class FanCurveCanvas: NSView {
    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    var onSelect: ((UUID) -> Void)?
    var onChange: ((UUID, Double, Double) -> Void)?

    private var points: [FanCurvePoint] = []
    private var selectedID: UUID?
    private var current: (celsius: Double, percent: Double)?
    private var alertCelsius: Double?
    private var handles: [UUID: CurveHandle] = [:]
    private var dragging: FanCurvePoint?
    var isDragging: Bool { dragging != nil }
    private var grabOffset = CGPoint.zero
    let unit: TemperatureUnit
    private let minC = FanCurveProfile.minimumCelsius
    private let maxC = FanCurveProfile.maximumCelsius
    private var plot: CGRect {
        CGRect(x: 34, y: 8, width: bounds.width - 42, height: bounds.height - 32)
    }

    init(frame: NSRect, unit: TemperatureUnit) {
        self.unit = unit
        super.init(frame: frame)
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel(FanitoLocalization.string("Draggable temperature curve"))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func update(
        points: [FanCurvePoint], selected: UUID,
        current: (celsius: Double, percent: Double)?, alertCelsius: Double?
    ) {
        if self.points != points || selectedID != selected {
            if self.points != points { dragging = nil }
            self.points = points
            selectedID = selected
            for (id, handle) in handles where !points.contains(where: { $0.id == id }) {
                handle.removeFromSuperview()
                handles[id] = nil
            }
            for point in points where handles[point.id] == nil {
                let handle = CurveHandle(id: point.id)
                handles[point.id] = handle
                addSubview(handle)
            }
            updateHandles()
            setAccessibilityValue(FanitoLocalization.format("%d control points", points.count))
            needsDisplay = true
        }
        if self.current?.celsius != current?.celsius || self.current?.percent != current?.percent
            || self.alertCelsius != alertCelsius {
            self.current = current
            self.alertCelsius = alertCelsius
            needsDisplay = true
        }
    }

    private func position(_ celsius: Double, _ percent: Double) -> CGPoint {
        let tx = (min(max(celsius, minC), maxC) - minC) / (maxC - minC)
        let ty = min(max(percent, 0), 100) / 100
        return CGPoint(x: plot.minX + plot.width * tx, y: plot.maxY - plot.height * ty)
    }

    private var displayPoints: [FanCurvePoint] {
        guard let dragging else { return points }
        return points.map { $0.id == dragging.id ? dragging : $0 }.sorted { $0.celsius < $1.celsius }
    }

    private func updateHandles() {
        for (index, point) in displayPoints.enumerated() {
            guard let handle = handles[point.id] else { continue }
            let center = position(point.celsius, point.percent)
            handle.setFrameOrigin(CGPoint(x: center.x - 14, y: center.y - 14))
            handle.toolTip = "\(unit.rounded(point.celsius))\(unit.symbol), \(Int(point.percent.rounded()))%"
            handle.setAccessibilityLabel(FanitoLocalization.format("Control point %d", index + 1))
            handle.setAccessibilityValue(handle.toolTip)
            handle.setAccessibilitySelected(selectedID == point.id)
            handle.needsDisplay = true
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        let theme = FanitoSettingsTheme.self
        func vertical(_ x: CGFloat, color: NSColor) {
            let path = NSBezierPath()
            path.move(to: CGPoint(x: x, y: plot.minY))
            path.line(to: CGPoint(x: x, y: plot.maxY))
            path.setLineDash([3, 3], count: 2, phase: 0)
            color.setStroke()
            path.stroke()
        }
        func label(_ text: String, x: CGFloat, y: CGFloat, color: NSColor, trailing: Bool = false, capsule: Bool = false) {
            let value = NSAttributedString(string: text, attributes: [
                .font: NSFont.fanitoDigits(ofSize: 10, weight: .regular),
                .foregroundColor: color
            ])
            let size = value.size()
            let left = x - (trailing ? size.width : size.width / 2)
            let right = bounds.maxX - size.width - (capsule ? 8 : 0)
            let origin = CGPoint(x: min(left, right), y: y - size.height / 2)
            if capsule {
                let rect = CGRect(x: origin.x - 8, y: y - 10, width: size.width + 16, height: 20)
                let path = NSBezierPath(roundedRect: rect, xRadius: 10, yRadius: 10)
                theme.surface.setFill()
                path.fill()
                theme.border.setStroke()
                path.lineWidth = 0.5
                path.stroke()
            }
            value.draw(at: origin)
        }

        if let alertCelsius, alertCelsius < maxC {
            let x = position(alertCelsius, 0).x
            theme.error.opacity(0.1).setFill()
            CGRect(x: x, y: plot.minY, width: plot.maxX - x, height: plot.height).fill()
            vertical(x, color: theme.error.opacity(0.7))
            label(FanitoLocalization.format("CPU alert %d°", unit.rounded(alertCelsius)),
                  x: (x + plot.maxX) / 2, y: plot.maxY - 10, color: theme.error)
        }
        let grid = NSBezierPath()
        for percent in stride(from: 0, through: 100, by: 20) {
            let y = position(minC, Double(percent)).y
            grid.move(to: CGPoint(x: plot.minX, y: y))
            grid.line(to: CGPoint(x: plot.maxX, y: y))
            label("\(percent)%", x: plot.minX - 4, y: y, color: theme.secondaryText, trailing: true)
        }
        for celsius in stride(from: Int(minC), through: Int(maxC), by: 10) {
            let x = position(Double(celsius), 0).x
            grid.move(to: CGPoint(x: x, y: plot.minY))
            grid.line(to: CGPoint(x: x, y: plot.maxY))
            label("\(unit.rounded(Double(celsius)))°", x: x, y: plot.maxY + 13, color: theme.secondaryText)
        }
        theme.separator.setStroke()
        grid.stroke()

        let curve = TemperatureFanCurve(points: displayPoints)
        let path = NSBezierPath()
        path.move(to: position(minC, curve.percent(at: minC)))
        for step in 1...96 {
            let celsius = minC + (maxC - minC) * Double(step) / 96
            path.line(to: position(celsius, curve.percent(at: celsius)))
        }
        path.lineJoinStyle = .round
        path.lineWidth = 2
        theme.primaryText.opacity(0.95).setStroke()
        path.stroke()
        path.line(to: position(maxC, 0))
        path.line(to: position(minC, 0))
        path.close()
        theme.primaryText.opacity(0.07).setFill()
        path.fill()

        if let current {
            let center = position(current.celsius, current.percent)
            vertical(center.x, color: theme.accent)
            theme.accent.setFill()
            NSBezierPath(ovalIn: CGRect(x: center.x - 4, y: center.y - 4, width: 8, height: 8)).fill()
        }
        if let dragging {
            let center = position(dragging.celsius, dragging.percent)
            label("\(unit.rounded(dragging.celsius))\(unit.symbol) · \(Int(dragging.percent.rounded()))%",
                  x: min(max(center.x, plot.minX + 30), plot.maxX - 30),
                  y: center.y + (dragging.percent > 85 ? 22 : -22), color: theme.primaryText, capsule: true)
        }
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
    }

    fileprivate func select(_ id: UUID) {
        window?.makeFirstResponder(self)
        onSelect?(id)
    }

    fileprivate func beginDrag(_ id: UUID, event: NSEvent) {
        select(id)
        guard let point = points.first(where: { $0.id == id }) else { return }
        let origin = position(point.celsius, point.percent)
        let location = convert(event.locationInWindow, from: nil)
        grabOffset = CGPoint(x: location.x - origin.x, y: location.y - origin.y)
        dragging = point
        needsDisplay = true
    }

    fileprivate func drag(_ event: NSEvent, finished: Bool) {
        guard let dragging, let point = points.first(where: { $0.id == dragging.id }) else { return }
        let location = convert(event.locationInWindow, from: nil)
        let tx = (location.x - grabOffset.x - plot.minX) / plot.width
        let ty = (plot.maxY - location.y + grabOffset.y) / plot.height
        let celsius = FanCurveEditing.freeCelsius(
            requested: minC + (maxC - minC) * tx, current: point.celsius,
            occupied: points.filter { $0.id != point.id }.map(\.celsius)
        )
        let percent = min(max((ty * 100).rounded(), 0), 100)
        // 拖动时只预览，不把中间值下发给运行中的风扇。
        if finished {
            self.dragging = nil
            onChange?(point.id, celsius, percent)
        } else {
            self.dragging = FanCurvePoint(id: point.id, celsius: celsius, percent: percent)
        }
        updateHandles()
        needsDisplay = true
    }

    override func keyDown(with event: NSEvent) {
        guard let selectedID, dragging == nil else { return super.keyDown(with: event) }
        let step = event.modifierFlags.contains(.shift) ? 5.0 : 1.0
        switch event.specialKey {
        case .leftArrow: nudge(selectedID, celsius: -step)
        case .rightArrow: nudge(selectedID, celsius: step)
        case .upArrow: nudge(selectedID, percent: step)
        case .downArrow: nudge(selectedID, percent: -step)
        default: super.keyDown(with: event)
        }
    }

    fileprivate func nudge(_ id: UUID, celsius: Double = 0, percent: Double = 0) {
        guard let index = points.firstIndex(where: { $0.id == id }) else { return }
        let point = points[index]
        let range = FanCurveEditing.celsiusRange(in: points, at: index)
        let nextCelsius = min(max(point.celsius + celsius, range.lowerBound), range.upperBound)
        let nextPercent = min(max(point.percent + percent, 0), 100)
        guard nextCelsius != point.celsius || nextPercent != point.percent else { return }
        onChange?(point.id, nextCelsius, nextPercent)
    }
}

private final class CurveHandle: NSView {
    let id: UUID
    private var canvas: FanCurveCanvas? { superview as? FanCurveCanvas }
    private var hovering = false

    init(id: UUID) {
        self.id = id
        super.init(frame: NSRect(x: 0, y: 0, width: 28, height: 28))
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeInKeyWindow], owner: self))
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        let actions = [("Raise temperature", 1.0, 0.0), ("Lower temperature", -1.0, 0.0),
                       ("Raise fan speed", 0.0, 1.0), ("Lower fan speed", 0.0, -1.0)]
        setAccessibilityCustomActions(actions.map { name, temperature, speed in
            NSAccessibilityCustomAction(name: FanitoLocalization.string(name)) { [weak self] in
                guard let canvas = self?.canvas else { return false }
                canvas.select(id)
                canvas.nudge(id, celsius: temperature, percent: speed)
                return true
            }
        })
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func accessibilityPerformPress() -> Bool {
        canvas?.select(id)
        return true
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        hypot(point.x - frame.midX, point.y - frame.midY) <= 14 ? self : nil
    }

    override func resetCursorRects() { addCursorRect(bounds, cursor: .openHand) }
    override func mouseEntered(with event: NSEvent) { hovering = true; needsDisplay = true }
    override func mouseExited(with event: NSEvent) { hovering = false; needsDisplay = true }
    override func mouseDown(with event: NSEvent) { canvas?.beginDrag(id, event: event) }
    override func mouseDragged(with event: NSEvent) { canvas?.drag(event, finished: false) }
    override func mouseUp(with event: NSEvent) { canvas?.drag(event, finished: true) }

    override func draw(_ dirtyRect: NSRect) {
        let ink = FanitoSettingsTheme.primaryText
        if isAccessibilitySelected() {
            ink.opacity(0.18).setFill()
            NSBezierPath(ovalIn: bounds.insetBy(dx: 3, dy: 3)).fill()
        }
        let inset: CGFloat = hovering ? 8.5 : 9
        ink.opacity(0.96).setFill()
        NSBezierPath(ovalIn: bounds.insetBy(dx: inset, dy: inset)).fill()
        NSColor.black.opacity(0.35).setStroke()
        NSBezierPath(ovalIn: bounds.insetBy(dx: inset + 0.5, dy: inset + 0.5)).stroke()
    }
}
