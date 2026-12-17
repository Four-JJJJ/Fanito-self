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
            guard let minimum = fan.minimumRPM, let maximum = fan.maximumRPM,
                  minimum >= 0, maximum > minimum else { return nil }
            return Int(exactly: FanController.rpm(forPercent: percent, minimumRPM: minimum, maximumRPM: maximum).rounded())
        }
        guard !values.isEmpty, values.count == fans.count else { return nil }
        return values.map(String.init).joined(separator: " · ") + " rpm"
    }
}

/// 可拖动的温度曲线图：横轴温度，纵轴转速百分比。
/// 鼠标靠近曲线时出现「+」，点一下加点并可以接着拖；其余地方悬停显示这个温度对应的转速。
final class FanCurveCanvas: NSView {
    /// 「现在」这条竖线上的标记。
    struct LiveMarker: Equatable {
        var celsius: Double
        /// 运行中的预设实际在跑的百分比（实心点）；没在运行时为 nil。
        var actual: Double?
        /// 空心圈：运行中是还在追的目标，没在运行时是按曲线的预估；已经追上时为 nil。
        var target: Double?
    }

    private enum Hover: Equatable {
        case add(celsius: Double, percent: Double)
        case reading(celsius: Double)
    }

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    var onSelect: ((UUID?) -> Void)?
    var onChange: ((UUID, Double, Double) -> Void)?
    /// 点曲线加点：按住拖的过程只在图上预览，松手才带着最终的温度和转速交出去。
    var onAdd: ((Double, Double) -> Void)?
    var onInsert: ((UUID) -> Void)?
    var onRemove: ((UUID) -> Void)?
    /// 某个百分比的约合转速，跟在悬停和拖动的读数后面。
    var rpmText: ((Double) -> String?)?
    /// 浮在图上的编辑框：鼠标在它上面时不出悬停读数。
    weak var overlay: NSView?

    private var points: [FanCurvePoint] = []
    private var selectedID: UUID?
    private var live: LiveMarker?
    private var alertCelsius: Double?
    private var hover: Hover?
    private var handles: [UUID: CurveHandle] = [:]
    private let readout = CurveReadout()
    private var dragging: FanCurvePoint?
    /// 按住「+」正在加的点，松手前不在曲线里
    private var newPoint: FanCurvePoint?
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
        readout.frame = bounds
        readout.autoresizingMask = [.width, .height]
        addSubview(readout)
        addTrackingArea(NSTrackingArea(
            rect: .zero, options: [.activeInKeyWindow, .inVisibleRect, .mouseEnteredAndExited, .mouseMoved], owner: self
        ))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func update(points: [FanCurvePoint], selected: UUID?, live: LiveMarker?, alertCelsius: Double?) {
        if self.points != points || selectedID != selected {
            if self.points != points {
                dragging = nil
                newPoint = nil
                setHover(nil)
            }
            self.points = points
            selectedID = selected
            for (id, handle) in handles where !points.contains(where: { $0.id == id }) {
                handle.removeFromSuperview()
                handles[id] = nil
            }
            for point in points where handles[point.id] == nil {
                let handle = CurveHandle(id: point.id)
                handles[point.id] = handle
                // 手柄插在气泡层下面，气泡始终盖在手柄上
                addSubview(handle, positioned: .below, relativeTo: readout)
            }
            updateHandles()
            setAccessibilityValue(FanitoLocalization.format("%d control points", points.count))
            redraw()
        }
        if self.live != live || self.alertCelsius != alertCelsius {
            self.live = live
            self.alertCelsius = alertCelsius
            redraw()
        }
    }

    /// 控制点现在画在哪（拖动中取拖到的位置），编辑框据此贴过去。
    func location(of id: UUID) -> CGPoint? {
        displayPoints.first { $0.id == id }.map { position($0.celsius, $0.percent) }
    }

    private func position(_ celsius: Double, _ percent: Double) -> CGPoint {
        let tx = (min(max(celsius, minC), maxC) - minC) / (maxC - minC)
        let ty = min(max(percent, 0), 100) / 100
        return CGPoint(x: plot.minX + plot.width * tx, y: plot.maxY - plot.height * ty)
    }

    private var displayPoints: [FanCurvePoint] {
        guard let dragging else { return points }
        // 拖动中的点换成预览位置；正在加的点还不在曲线里，直接放进去
        return (points.filter { $0.id != dragging.id } + [dragging]).sorted { $0.celsius < $1.celsius }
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

    private func degrees(_ celsius: Double) -> String { "\(unit.rounded(celsius))\(unit.symbol)" }

    override func draw(_ dirtyRect: NSRect) {
        let theme = FanitoSettingsTheme.self
        let plot = plot
        func label(_ text: String, _ color: NSColor) -> NSAttributedString {
            NSAttributedString(string: text, attributes: [
                .font: NSFont.fanitoDigits(ofSize: 10, weight: .regular), .foregroundColor: color
            ])
        }
        func vertical(_ x: CGFloat, color: NSColor, dash: [CGFloat] = []) {
            let path = NSBezierPath()
            path.move(to: CGPoint(x: x, y: plot.minY))
            path.line(to: CGPoint(x: x, y: plot.maxY))
            if !dash.isEmpty { path.setLineDash(dash, count: dash.count, phase: 0) }
            color.setStroke()
            path.stroke()
        }
        func circle(_ center: CGPoint, radius: CGFloat) -> NSBezierPath {
            NSBezierPath(ovalIn: CGRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2))
        }

        // 横线每 25% 一条，0% 是底线；左边只标 0、50、100%，竖向不画网格
        for percent in stride(from: 0, through: 100, by: 25) {
            let y = position(minC, Double(percent)).y
            let rule = NSBezierPath()
            rule.move(to: CGPoint(x: plot.minX, y: y))
            rule.line(to: CGPoint(x: plot.maxX, y: y))
            theme.primaryText.opacity(percent == 0 ? 0.16 : 0.07).setStroke()
            rule.stroke()
            if percent % 50 == 0 {
                let text = label("\(percent)%", theme.secondaryText)
                let size = text.size()
                text.draw(at: CGPoint(x: plot.minX - 8 - size.width, y: y - size.height / 2))
            }
        }
        for celsius in stride(from: Int(minC), through: Int(maxC), by: 10) {
            let text = label("\(unit.rounded(Double(celsius)))°", theme.secondaryText)
            let size = text.size()
            let x = position(Double(celsius), 0).x
            // 两头的刻度往里靠，不出图
            let left = celsius == Int(minC) ? x : celsius == Int(maxC) ? x - size.width : x - size.width / 2
            text.draw(at: CGPoint(x: left, y: plot.maxY + 13 - size.height / 2))
        }

        if let alertCelsius, alertCelsius < maxC {
            let x = position(alertCelsius, 0).x
            theme.error.opacity(0.05).setFill()
            CGRect(x: x, y: plot.minY, width: plot.maxX - x, height: plot.height).fill()
            vertical(x, color: theme.error.opacity(0.8), dash: [3, 3])
            let text = label(FanitoLocalization.format("CPU alert %d°", unit.rounded(alertCelsius)), theme.error)
            let width = text.size().width
            // 贴在虚线右边的顶上，右边放不下就放左边
            text.draw(at: CGPoint(x: x + 6 + width <= plot.maxX ? x + 6 : x - 6 - width, y: plot.minY + 3))
        }

        let curve = TemperatureFanCurve(points: displayPoints)
        let path = NSBezierPath()
        path.move(to: position(minC, curve.percent(at: minC)))
        for step in 1...96 {
            let celsius = minC + (maxC - minC) * Double(step) / 96
            path.line(to: position(celsius, curve.percent(at: celsius)))
        }
        let area = NSBezierPath()
        area.append(path)
        area.line(to: CGPoint(x: plot.maxX, y: plot.maxY))
        area.line(to: CGPoint(x: plot.minX, y: plot.maxY))
        area.close()
        NSGraphicsContext.saveGraphicsState()
        area.addClip()
        // 曲线下面上浓下淡，比整块灰底轻
        NSGradient(starting: theme.primaryText.opacity(0.1), ending: theme.primaryText.opacity(0))?
            .draw(from: CGPoint(x: 0, y: plot.minY), to: CGPoint(x: 0, y: plot.maxY), options: [])
        NSGraphicsContext.restoreGraphicsState()
        path.lineJoinStyle = .round
        path.lineCapStyle = .round
        path.lineWidth = 2
        theme.primaryText.setStroke()
        path.stroke()

        if let live {
            vertical(position(live.celsius, 0).x, color: theme.accent.opacity(0.45))
            let dot = live.actual.map { position(live.celsius, $0) }
            if let target = live.target {
                let ring = position(live.celsius, target)
                if let dot {
                    let link = NSBezierPath()
                    link.move(to: dot)
                    link.line(to: ring)
                    link.setLineDash([2, 2.5], count: 2, phase: 0)
                    link.lineWidth = 1.5
                    theme.accent.setStroke()
                    link.stroke()
                }
                let outline = circle(ring, radius: 4.5)
                theme.surface.setFill()
                outline.fill()
                outline.lineWidth = 1.5
                theme.accent.setStroke()
                outline.stroke()
            }
            if let dot {
                theme.accent.setFill()
                circle(dot, radius: 4.5).fill()
            }
        }

        if let dragging, newPoint != nil {
            CurveHandle.drawDot(at: position(dragging.celsius, dragging.percent), selected: true, hovering: false)
        }

        switch hover {
        case .reading(let celsius)?:
            let percent = curve.percent(at: celsius)
            let point = position(celsius, percent)
            vertical(point.x, color: theme.primaryText.opacity(0.22), dash: [2, 3])
            theme.primaryText.setFill()
            circle(point, radius: 3).fill()
        case .add(let celsius, let percent)?:
            let point = position(celsius, percent)
            let ghost = circle(point, radius: 7)
            theme.surface.setFill()
            ghost.fill()
            ghost.lineWidth = 1.5
            theme.primaryText.opacity(0.55).setStroke()
            ghost.stroke()
            let plus = NSBezierPath()
            plus.move(to: CGPoint(x: point.x - 3, y: point.y))
            plus.line(to: CGPoint(x: point.x + 3, y: point.y))
            plus.move(to: CGPoint(x: point.x, y: point.y - 3))
            plus.line(to: CGPoint(x: point.x, y: point.y + 3))
            plus.lineWidth = 1.5
            plus.lineCapStyle = .round
            theme.primaryText.opacity(0.7).setStroke()
            plus.stroke()
        case nil:
            break
        }
    }

    /// 拖动、悬停加点和悬停读数时的气泡内容。
    private var bubble: CurveReadout.Bubble? {
        if let dragging {
            return .init(title: "\(degrees(dragging.celsius)) · \(Int(dragging.percent.rounded()))%",
                         detail: rpmText?(dragging.percent), anchor: position(dragging.celsius, dragging.percent))
        }
        switch hover {
        case .reading(let celsius)?:
            let percent = TemperatureFanCurve(points: points).percent(at: celsius)
            return .init(title: "\(degrees(celsius)) → \(Int(percent.rounded()))%",
                         detail: rpmText?(percent), anchor: position(celsius, percent))
        case .add(let celsius, let percent)?:
            return .init(title: FanitoLocalization.format("Click to add · %@", "\(degrees(celsius)) · \(Int(percent))%"),
                         detail: nil, anchor: position(celsius, percent))
        case nil:
            return nil
        }
    }

    /// 重画曲线，气泡那一层跟着换内容。
    private func redraw() {
        needsDisplay = true
        readout.bubble = bubble
    }

    // MARK: 鼠标和键盘

    override func mouseMoved(with event: NSEvent) {
        setHover(hover(at: convert(event.locationInWindow, from: nil)))
    }

    override func mouseExited(with event: NSEvent) { setHover(nil) }

    private func setHover(_ next: Hover?) {
        guard hover != next else { return }
        // 「+」能点，换成小手；离开时换回箭头，别的光标（手柄、输入框）由各自的区域管
        if case .add = next {
            NSCursor.pointingHand.set()
        } else if case .add = hover {
            NSCursor.arrow.set()
        }
        hover = next
        redraw()
    }

    private func hover(at location: CGPoint) -> Hover? {
        guard dragging == nil, plot.insetBy(dx: 0, dy: -10).contains(location) else { return nil }
        if let overlay, !overlay.isHidden, let container = overlay.superview,
           overlay.hitTest(convert(location, to: container)) != nil {
            return nil
        }
        // 手柄自己有悬停效果，靠近手柄时不出加点和读数
        guard !handles.values.contains(where: { hypot($0.frame.midX - location.x, $0.frame.midY - location.y) < 16 }) else {
            return nil
        }
        let celsius = min(max((minC + (location.x - plot.minX) / plot.width * (maxC - minC)).rounded(), minC), maxC)
        let percent = TemperatureFanCurve(points: points).percent(at: celsius)
        if points.count < FanCurveProfile.maximumPointCount,
           !points.contains(where: { $0.celsius.rounded() == celsius }),
           abs(position(celsius, percent).y - location.y) <= 10 {
            return .add(celsius: celsius, percent: percent.rounded())
        }
        return .reading(celsius: celsius)
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        let location = convert(event.locationInWindow, from: nil)
        if case .add(let celsius, let percent) = hover(at: location) {
            // 新点先只在图上预览，松手才写进曲线，拖动中不把中间值下发给运行中的风扇
            let point = FanCurvePoint(celsius: celsius, percent: percent)
            newPoint = point
            startDrag(point, at: location)
        }
        onSelect?(nil)
    }

    override func mouseDragged(with event: NSEvent) { drag(event, finished: false) }
    override func mouseUp(with event: NSEvent) { drag(event, finished: true) }

    override func becomeFirstResponder() -> Bool {
        // 用 Tab 切进来时先选中第一个点，方向键马上能用；鼠标点进来不自动选
        if selectedID == nil, NSApp.currentEvent?.type == .keyDown, let first = points.first { onSelect?(first.id) }
        return super.becomeFirstResponder()
    }

    fileprivate func select(_ id: UUID) {
        window?.makeFirstResponder(self)
        onSelect?(id)
    }

    fileprivate func beginDrag(_ id: UUID, at location: CGPoint) {
        // 先让输入框交出焦点，把没按回车的值提交掉；曲线刷新完再开始拖，拖动状态才不会被这次刷新清掉
        window?.makeFirstResponder(self)
        guard let point = points.first(where: { $0.id == id }) else { return }
        startDrag(point, at: location)
        onSelect?(id)
    }

    /// 先记下在拖再通知选中，编辑框看到正在拖就先不出来。
    private func startDrag(_ point: FanCurvePoint, at location: CGPoint) {
        let origin = position(point.celsius, point.percent)
        grabOffset = CGPoint(x: location.x - origin.x, y: location.y - origin.y)
        dragging = point
        setHover(nil)
        redraw()
    }

    fileprivate func drag(_ event: NSEvent, finished: Bool) {
        guard let dragging, let point = points.first(where: { $0.id == dragging.id }) ?? newPoint else { return }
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
            if newPoint != nil {
                newPoint = nil
                onAdd?(celsius, percent)
            } else {
                onChange?(point.id, celsius, percent)
            }
        } else {
            self.dragging = FanCurvePoint(id: point.id, celsius: celsius, percent: percent)
        }
        updateHandles()
        redraw()
    }

    override func keyDown(with event: NSEvent) {
        guard dragging == nil else { return super.keyDown(with: event) }
        let arrows: [NSEvent.SpecialKey] = [.leftArrow, .rightArrow, .upArrow, .downArrow]
        guard let selectedID else {
            // 没选中时按方向键先选中第一个点
            if let key = event.specialKey, arrows.contains(key), let first = points.first {
                onSelect?(first.id)
            } else {
                super.keyDown(with: event)
            }
            return
        }
        let step = event.modifierFlags.contains(.shift) ? 5.0 : 1.0
        switch event.specialKey {
        case .leftArrow: nudge(selectedID, celsius: -step)
        case .rightArrow: nudge(selectedID, celsius: step)
        case .upArrow: nudge(selectedID, percent: step)
        case .downArrow: nudge(selectedID, percent: -step)
        case .delete, .backspace, .deleteForward: onRemove?(selectedID)
        default:
            if event.charactersIgnoringModifiers == "\u{1b}" { onSelect?(nil) } else { super.keyDown(with: event) }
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
        let nudges = [("Raise temperature", 1.0, 0.0), ("Lower temperature", -1.0, 0.0),
                      ("Raise fan speed", 0.0, 1.0), ("Lower fan speed", 0.0, -1.0)]
        // 悬停加点和 ⌫ 删点读屏用不上，加点、删点也放进操作里
        let edits: [(String, (FanCurveCanvas) -> Void)] = [
            ("Add a control point after this one", { $0.onInsert?(id) }),
            ("Remove this control point", { $0.onRemove?(id) })
        ]
        setAccessibilityCustomActions(nudges.map { name, temperature, speed in
            NSAccessibilityCustomAction(name: FanitoLocalization.string(name)) { [weak self] in
                guard let canvas = self?.canvas else { return false }
                canvas.select(id)
                canvas.nudge(id, celsius: temperature, percent: speed)
                return true
            }
        } + edits.map { name, run in
            NSAccessibilityCustomAction(name: FanitoLocalization.string(name)) { [weak self] in
                guard let canvas = self?.canvas else { return false }
                run(canvas)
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
    override func mouseDown(with event: NSEvent) {
        guard let canvas else { return }
        canvas.beginDrag(id, at: canvas.convert(event.locationInWindow, from: nil))
    }
    override func mouseDragged(with event: NSEvent) { canvas?.drag(event, finished: false) }
    override func mouseUp(with event: NSEvent) { canvas?.drag(event, finished: true) }

    override func draw(_ dirtyRect: NSRect) {
        Self.drawDot(at: CGPoint(x: bounds.midX, y: bounds.midY), selected: isAccessibilitySelected(), hovering: hovering)
    }

    /// 控制点的样子；正在加的点还没有手柄，画布也用它来画。
    static func drawDot(at center: CGPoint, selected: Bool, hovering: Bool) {
        let theme = FanitoSettingsTheme.self
        func circle(_ radius: CGFloat) -> NSBezierPath {
            NSBezierPath(ovalIn: CGRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2))
        }
        if selected {
            let ring = circle(10)
            theme.accent.opacity(0.18).setFill()
            ring.fill()
            ring.lineWidth = 2
            theme.accent.setStroke()
            ring.stroke()
        }
        let dot = circle(hovering ? 6.5 : 5.5)
        theme.primaryText.setFill()
        dot.fill()
        dot.lineWidth = 2
        theme.surface.setStroke()
        dot.stroke()
    }
}

/// 读数气泡单独一层，盖在手柄上面，不拦鼠标。
private final class CurveReadout: NSView {
    struct Bubble: Equatable {
        var title: String
        var detail: String?
        var anchor: CGPoint
    }

    override var isFlipped: Bool { true }
    var bubble: Bubble? {
        didSet { if bubble != oldValue { needsDisplay = true } }
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    /// 默认在点上方，太靠上就放到下方，左右不出图。
    override func draw(_ dirtyRect: NSRect) {
        guard let bubble else { return }
        let theme = FanitoSettingsTheme.self
        let anchor = bubble.anchor
        let font = NSFont.fanitoDigits(ofSize: 11, weight: .regular)
        let text = NSMutableAttributedString(string: bubble.title, attributes: [.font: font, .foregroundColor: theme.primaryText])
        if let detail = bubble.detail {
            text.append(NSAttributedString(string: "   " + detail, attributes: [.font: font, .foregroundColor: theme.secondaryText]))
        }
        let size = text.size()
        let width = ceil(size.width) + 16, height: CGFloat = 22
        let y = anchor.y - 16 - height >= 0 ? anchor.y - 16 - height : anchor.y + 16
        let rect = CGRect(x: min(max(anchor.x - width / 2, 0), bounds.width - width), y: y, width: width, height: height)
        let path = NSBezierPath(roundedRect: rect.insetBy(dx: 0.25, dy: 0.25), xRadius: 6, yRadius: 6)
        NSGraphicsContext.saveGraphicsState()
        let shadow = NSShadow()
        shadow.shadowColor = NSColor.black.withAlphaComponent(0.14)
        shadow.shadowBlurRadius = 6
        // NSShadow 的偏移不跟着翻转坐标走，正值才是往下
        shadow.shadowOffset = NSSize(width: 0, height: 2)
        shadow.set()
        theme.popover.setFill()
        path.fill()
        NSGraphicsContext.restoreGraphicsState()
        theme.border.setStroke()
        path.lineWidth = 0.5
        path.stroke()
        text.draw(at: CGPoint(x: rect.minX + 8, y: rect.midY - size.height / 2))
    }
}
