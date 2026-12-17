import AppKit

/// 一次采样重画一次历史图，采样之间只在合成层平移一格。悬停时取消位移，保证指针和读数一致。
final class HistorySparkline: NSView {
    override var isFlipped: Bool { true }
    private let id: SystemBlockID
    private var dates: [Date] = []
    private var primary: [Double] = []
    private var secondary: [Double] = []
    private var hovered: Int?
    private var active = false
    private let slots = 30
    /// GPU 折线固定画最近 60 秒该有的点数并靠右对齐。按窗口里实际点数铺满时点数会多一个少一个地跳，格宽跟着变，滑动就会往回缩一下
    private var gpuSlots = 60
    var step: CGFloat {
        bounds.width / CGFloat(id == .gpu ? gpuSlots - 1 : slots)
    }
    private var first: Int { (id == .gpu ? gpuSlots : slots) - dates.count }

    init(id: SystemBlockID, frame: NSRect) {
        self.id = id
        super.init(frame: frame)
        wantsLayer = true
        setAccessibilityLabel(FanitoLocalization.string("Interactive history chart"))
    }

    required init?(coder: NSCoder) { fatalError() }

    func index(at point: CGPoint) -> Int {
        let position = point.x / step
        return (id == .gpu ? Int(position.rounded()) : Int(position)) - first
    }

    func update(monitor: SystemMonitor, cursor: CGPoint?, active: Bool, tip: ChartTooltipView) {
        let times = id == .gpu ? monitor.gpuHistoryDates : monitor.recentHistoryDates
        if id == .gpu { gpuSlots = max(2, Int((60 / monitor.samplingInterval).rounded())) }
        let changed = dates.last != times.last || dates.count != min(id == .gpu ? gpuSlots : slots, times.count)
        if changed {
            switch id {
            case .gpu:
                let end = min(monitor.gpuHistory.count, times.count)
                let range = max(0, end - gpuSlots)..<end
                primary = Array(monitor.gpuHistory[range])
                dates = Array(times[range])
            case .network, .storage:
                let a = id == .network ? monitor.downloadHistory : monitor.diskReadHistory
                let b = id == .network ? monitor.uploadHistory : monitor.diskWriteHistory
                let end = min(a.count, b.count, times.count)
                let range = max(0, end - slots)..<end
                primary = Array(a[range])
                secondary = Array(b[range])
                dates = Array(times[range])
            default:
                return
            }
        }

        let index: Int? = cursor.flatMap {
            let index = self.index(at: $0)
            return dates.indices.contains(index) ? index : nil
        }
        let motion = active && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        if changed || index != hovered || motion != self.active {
            self.active = motion
            hovered = index
            needsDisplay = true
            slide()
        }
        guard let index, let clip = superview, let host = clip.superview else {
            tip.removeFromSuperview()
            return
        }
        let rows: [ChartTooltip.Row]
        let x: CGFloat
        if id == .gpu {
            rows = [.init(name: "GPU", value: PanelFormat.percent(primary[index]))]
            x = CGFloat(first + index) * step
        } else {
            rows = [
                .init(name: FanitoLocalization.string(id == .network ? "Download" : "Read"), value: PanelFormat.rate(primary[index])),
                .init(name: FanitoLocalization.string(id == .network ? "Upload" : "Write"), value: PanelFormat.rate(secondary[index]))
            ]
            x = (CGFloat(first + index) + 0.5) * step - (id == .storage ? 0.8 : 0)
        }
        tip.show(ChartTooltip(title: ChartTooltip.time(dates[index]), rows: rows), in: host,
                 at: CGPoint(x: x + clip.frame.minX, y: clip.frame.minY), width: bounds.width + clip.frame.minX)
        if tip.frame.minX < clip.frame.minX {
            tip.setFrameOrigin(NSPoint(x: clip.frame.minX, y: tip.frame.minY))
        }
    }

    private func slide() {
        layer?.removeAnimation(forKey: "slide")
        guard active, hovered == nil, dates.count > 1, let latest = dates.last else { return }
        let interval = min(max(latest.timeIntervalSince(dates[dates.count - 2]), 0.2), 3)
        let remaining = interval + min(0, latest.timeIntervalSinceNow)
        guard remaining > 0 else { return }
        let animation = CABasicAnimation(keyPath: "transform.translation.x")
        animation.fromValue = step * remaining / interval
        animation.toValue = 0
        animation.duration = remaining
        animation.timingFunction = CAMediaTimingFunction(name: .linear)
        layer?.add(animation, forKey: "slide")
    }

    override func draw(_ dirtyRect: NSRect) {
        switch id {
        case .gpu: drawGPU()
        case .network: drawNetwork()
        case .storage: drawDisk()
        default: break
        }
    }

    private func drawGPU() {
        guard primary.count > 1, let minValue = primary.min(), let maxValue = primary.max() else { return }
        let pad = (maxValue - minValue) * 0.15
        let range = max(0.001, maxValue - minValue + 2 * pad)
        func point(_ index: Int) -> CGPoint {
            CGPoint(x: CGFloat(first + index) * step,
                    y: 1 + (bounds.height - 2) * (1 - (primary[index] - minValue + pad) / range))
        }
        let path = NSBezierPath()
        path.move(to: point(0))
        for index in primary.indices.dropFirst() { path.line(to: point(index)) }
        path.lineWidth = 1.5
        path.lineCapStyle = .round
        path.lineJoinStyle = .round
        FanitoPalette.foreground.opacity(0.7).setStroke()
        path.stroke()
        path.line(to: CGPoint(x: bounds.width, y: bounds.height))
        path.line(to: CGPoint(x: point(0).x, y: bounds.height))
        FanitoPalette.foreground.opacity(0.07).setFill()
        path.fill()
        if let hovered {
            let p = point(hovered)
            FanitoPalette.foregroundTertiary.opacity(0.7).setFill()
            NSRect(x: p.x - 0.5, y: 0, width: 1, height: bounds.height).fill()
            FanitoPalette.foreground.opacity(0.9).setFill()
            NSBezierPath(ovalIn: NSRect(x: p.x - 3, y: p.y - 3, width: 6, height: 6)).fill()
        }
    }

    private func drawNetwork() {
        for column in 0..<slots {
            let index = column - first
            let lit = index == hovered
            let dim = hovered != nil && !lit ? 0.45 : 1.0
            let x = (CGFloat(column) + 0.5) * step
            for row in 0..<2 {
                let rate = index < 0 ? 0 : (row == 0 ? primary[index] : secondary[index])
                if rate < 1_000 {
                    (lit ? FanitoPalette.foreground.opacity(0.32) : FanitoPalette.track).setFill()
                } else {
                    let level = min(1, log10(rate / 1_000) / log10(50_000.0))
                    let base = row == 0 ? 0.75 : 0.55
                    FanitoPalette.foreground.opacity(lit ? 1 : (0.25 + base * level) * dim).setFill()
                }
                NSBezierPath(ovalIn: NSRect(x: x - 2.25, y: row == 0 ? 3.75 : 15.75, width: 4.5, height: 4.5)).fill()
            }
        }
    }

    private func drawDisk() {
        let top = max(1_000_000, primary.max() ?? 0, secondary.max() ?? 0)
        let width = max(1, step - 1.6)
        for index in dates.indices {
            let lit = index == hovered
            let dim = hovered != nil && !lit ? 0.45 : 1.0
            let up = max(1, primary[index] / top * 12)
            let down = max(1, secondary[index] / top * (bounds.height - 14))
            let x = CGFloat(first + index) * step
            FanitoPalette.foreground.opacity(lit ? 1 : 0.72 * dim).setFill()
            NSBezierPath(roundedRect: NSRect(x: x, y: 13 - up, width: width, height: up), xRadius: 1, yRadius: 1).fill()
            FanitoPalette.foreground.opacity(lit ? 0.6 : 0.32 * dim).setFill()
            NSBezierPath(roundedRect: NSRect(x: x, y: 14, width: width, height: down), xRadius: 1, yRadius: 1).fill()
        }
    }
}

/// 小图共用的浮层，标题可以是时间、状态或汇总值。
struct ChartTooltip: Equatable {
    struct Row: Equatable {
        let name: String
        let value: String
        var isEmphasized = false
        /// 数值的颜色，nil 用主色
        var tint: NSColor?
    }

    var title: String?
    let rows: [Row]
    /// 行下面的一段说明，超出宽度自动换行
    var note: String?

    static func time(_ date: Date) -> String {
        date.formatted(.dateTime.hour().minute().second().locale(FanitoLocalization.currentLanguage.locale))
    }
}

final class ChartTooltipView: NSView {
    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    static let fill = NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? NSColor(srgbRed: 0.2, green: 0.2, blue: 0.24, alpha: 0.94)
            : NSColor.white.withAlphaComponent(0.96)
    }

    private var model: ChartTooltip?
    private let font = NSFont.fanitoDigits(ofSize: 10.5, weight: .regular)
    private let bold = NSFont.fanitoDigits(ofSize: 10.5, weight: .semibold)
    private static let noteWidth: CGFloat = 232

    func show(_ tooltip: ChartTooltip?, in view: NSView, at point: CGPoint, width: CGFloat) {
        guard let tooltip else {
            removeFromSuperview()
            return
        }
        if superview !== view {
            removeFromSuperview()
            wantsLayer = true
            view.addSubview(self, positioned: .above, relativeTo: nil)
            layer?.zPosition = 100
            layer?.shadowColor = NSColor.black.cgColor
            layer?.shadowOpacity = 0.25
            layer?.shadowRadius = 6
            layer?.shadowOffset = CGSize(width: 0, height: 3)
        }
        if tooltip != model {
            model = tooltip
            let titleWidth = (tooltip.title ?? "").size(withAttributes: [.font: font]).width
            let rowWidth = tooltip.rows.map {
                $0.name.size(withAttributes: [.font: font]).width + 8 + $0.value.size(withAttributes: [.font: bold]).width
            }.max() ?? 0
            let note = tooltip.note.map {
                ($0 as NSString).boundingRect(with: NSSize(width: Self.noteWidth, height: .greatestFiniteMagnitude),
                                              options: .usesLineFragmentOrigin, attributes: [.font: font]).size
            } ?? .zero
            let count = tooltip.rows.count + (tooltip.title == nil ? 0 : 1)
            setFrameSize(NSSize(width: max(104, ceil(max(titleWidth, rowWidth, note.width)) + 16),
                                height: CGFloat(count * 15 + 10) + (tooltip.note == nil ? 0 : ceil(note.height) + 2)))
            needsDisplay = true
        }
        let x = min(max(point.x - bounds.width / 2, 0), max(0, width - bounds.width))
        setFrameOrigin(CGPoint(x: x, y: point.y - bounds.height - 4))
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let model else { return }
        let bg = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.25, dy: 0.25), xRadius: 8, yRadius: 8)
        Self.fill.setFill()
        bg.fill()
        FanitoPalette.panelLine.setStroke()
        bg.lineWidth = 0.5
        bg.stroke()
        var y: CGFloat = 6
        func label(_ text: String, highlighted: Bool) {
            text.draw(at: NSPoint(x: 8, y: y), withAttributes: [
                .font: font, .foregroundColor: highlighted ? FanitoPalette.foreground : FanitoPalette.foregroundSecondary
            ])
        }
        if let title = model.title {
            label(title, highlighted: false)
            y += 15
        }
        for row in model.rows {
            label(row.name, highlighted: row.isEmphasized)
            let x = bounds.width - 8 - row.value.size(withAttributes: [.font: bold]).width
            row.value.draw(at: NSPoint(x: x, y: y), withAttributes: [.font: bold, .foregroundColor: row.tint ?? FanitoPalette.foreground])
            y += 15
        }
        if let note = model.note {
            (note as NSString).draw(with: NSRect(x: 8, y: y + 1, width: bounds.width - 16, height: bounds.height - y - 1),
                                    options: .usesLineFragmentOrigin,
                                    attributes: [.font: font, .foregroundColor: FanitoPalette.foregroundSecondary])
        }
    }
}
