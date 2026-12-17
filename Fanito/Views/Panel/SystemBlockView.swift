import AppKit
import SwiftUI

/// 同行共用标题与小图基线。只让小图响应悬停位置的改变。
final class SystemBlockView: NSView {
    static let height: CGFloat = 68
    override var isFlipped: Bool { true }
    let id: SystemBlockID
    private let monitor: SystemMonitor
    private let icon = NSImageView(frame: NSRect(x: 12, y: 10, width: 14, height: 15))
    private let title = NSTextField(labelWithString: "")
    private let value = NSHostingView(rootView: SystemReading.metric(""))
    private let chart: NSView
    private let tip = ChartTooltipView(frame: .zero)
    private let hover = CALayer()
    private var cursor: CGPoint?
    private var active = false
    private var reducedMotion = false
    private var previousSample: Date?
    private var language: AppLanguage?
    private var mouseStart: CGPoint?
    private var previousAppearance: NSAppearance?
    var ghost = false {
        didSet {
            guard oldValue != ghost else { return }
            icon.isHidden = ghost
            title.isHidden = ghost || title.frame.maxX + 8 > value.frame.minX
            value.isHidden = ghost
            chart.isHidden = ghost
            needsDisplay = true
        }
    }

    init(id: SystemBlockID, monitor: SystemMonitor) {
        self.id = id
        self.monitor = monitor
        let rect = NSRect(x: 12, y: 33, width: 168, height: 24)
        switch id {
        case .cpu: chart = CoreBarsGraphic(frame: rect)
        case .memory: chart = MemoryCellsGraphic(frame: rect)
        case .power: chart = PowerFlowGraphic(frame: PowerFlowGraphic.frameInBlock)
        case .gpu, .network, .storage:
            let clip = NSView(frame: rect)
            clip.wantsLayer = true
            clip.clipsToBounds = true
            clip.addSubview(HistorySparkline(id: id, frame: clip.bounds))
            chart = clip
        }

        super.init(frame: NSRect(x: 0, y: 0, width: 192, height: Self.height))
        wantsLayer = true
        clipsToBounds = false
        hover.frame = bounds
        hover.cornerRadius = 12
        hover.cornerCurve = .continuous
        hover.opacity = 0
        layer?.addSublayer(hover)
        icon.image = NSImage(systemSymbolName: id.symbol, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 11, weight: .medium))
        icon.imageScaling = .scaleNone
        icon.contentTintColor = FanitoPalette.foregroundTertiary
        title.font = .fanito(ofSize: 11, weight: .semibold)
        title.textColor = FanitoPalette.foregroundTertiary
        value.sizingOptions = [.intrinsicContentSize]
        [icon, title, value, chart].forEach { addSubview($0) }
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.inVisibleRect, .activeAlways, .mouseEnteredAndExited, .mouseMoved], owner: self))
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func hitTest(_ point: NSPoint) -> NSView? { !isHidden && frame.contains(point) ? self : nil }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .openHand) }

    func refresh(active: Bool) {
        let appearance = effectiveAppearance
        guard self.active != active || active && (previousSample != monitor.snapshot.date ||
             language != FanitoLocalization.currentLanguage || previousAppearance !== appearance ||
             reducedMotion != NSWorkspace.shared.accessibilityDisplayShouldReduceMotion) else { return }
        self.active = active
        previousSample = monitor.snapshot.date
        language = FanitoLocalization.currentLanguage
        previousAppearance = appearance
        reducedMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        if active {
            updateHeader()
            appearance.performAsCurrentDrawingAppearance {
                hover.backgroundColor = FanitoPalette.foreground.opacity(0.05).cgColor
            }
        } else {
            clearHover()
        }
        updateChart(animated: active && !reducedMotion)
    }
    private func updateChart(animated: Bool) {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            CATransaction.begin()
            CATransaction.setDisableActions(!animated)
            CATransaction.setAnimationDuration(0.24)
            CATransaction.setAnimationTimingFunction(.init(name: .easeOut))
            let snapshot = monitor.snapshot
            if let cores = chart as? CoreBarsGraphic {
                let clusters = snapshot.cpuFrequency?.clusters ?? [:]
                cores.update(loads: snapshot.cpu.perCore, coreKinds: snapshot.host.coreKinds,
                             frequencies: snapshot.host.coreClusters.compactMapValues { clusters[$0] },
                             tint: snapshot.thermalPressure?.tint, cursor: cursor, tip: tip)
            } else if let memory = chart as? MemoryCellsGraphic {
                memory.update(memory: snapshot.memory, cursor: cursor, tip: tip)
            } else if let power = chart as? PowerFlowGraphic {
                power.update(power: snapshot.power, cursor: cursor, active: active, tip: tip)
            } else if let history = chart.subviews.first as? HistorySparkline {
                history.update(monitor: monitor, cursor: cursor, active: active, tip: tip)
            }
            CATransaction.commit()
        }
    }

    override func mouseEntered(with event: NSEvent) { mouseMoved(with: event) }

    override func mouseMoved(with event: NSEvent) {
        guard active, !ghost else { return }
        let point = convert(event.locationInWindow, from: nil)
        guard bounds.contains(point) else { clearHover(); return }
        setHover(true)
        let next = chart.frame.contains(point) ? CGPoint(x: point.x - chart.frame.minX, y: point.y - chart.frame.minY) : nil
        // 电源图的观察倾角跟着鼠标连续变，不等下面的格子变化
        (chart as? PowerFlowGraphic)?.pointer = next
        let previous = cursor
        cursor = next
        // 每个采样格只改一次高亮，鼠标在格内移动不重排图层。
        guard previous.map(hoverIndex) != next.map(hoverIndex) else { return }
        updateChart(animated: false)
    }

    private func hoverIndex(_ point: CGPoint) -> Int {
        switch id {
        case .cpu:
            return (chart as? CoreBarsGraphic)?.nearest(to: point) ?? 0
        case .memory:
            return MemoryCellsGraphic.cellIndex(at: point, in: chart.bounds.size)
        case .network, .storage, .gpu:
            return (chart.subviews.first as? HistorySparkline)?.index(at: point) ?? 0
        case .power:
            let count: CGFloat = monitor.snapshot.power.batteryPercent == nil ? 2 : 3
            return Int(point.x / chart.bounds.width * count)
        }
    }

    override func mouseExited(with event: NSEvent) { clearHover() }

    func clearHover() {
        setHover(false)
        guard cursor != nil else { return }
        cursor = nil
        tip.removeFromSuperview()
        if active { updateChart(animated: false) }
    }

    private func setHover(_ enabled: Bool) {
        let next: Float = enabled ? 1 : 0
        guard hover.opacity != next else { return }
        layer?.zPosition = CGFloat(next)
        CATransaction.begin()
        CATransaction.setDisableActions(reducedMotion)
        CATransaction.setAnimationDuration(0.12)
        hover.opacity = next
        CATransaction.commit()
    }

    override func mouseDown(with event: NSEvent) { mouseStart = event.locationInWindow }
    override func mouseUp(with event: NSEvent) { mouseStart = nil }

    override func mouseDragged(with event: NSEvent) {
        guard let start = mouseStart, hypot(start.x - event.locationInWindow.x, start.y - event.locationInWindow.y) > 3 else { return }
        mouseStart = nil
        (superview as? SystemSection)?.beginDrag(self, event: event)
    }

    private var lifted = false
    func dragImage() -> NSImage? {
        clearHover()
        guard let bitmap = bitmapImageRepForCachingDisplay(in: bounds) else { return nil }
        lifted = true
        cacheDisplay(in: bounds, to: bitmap)
        lifted = false
        let image = NSImage(size: bounds.size)
        image.addRepresentation(bitmap)
        return image
    }

    override func draw(_ dirtyRect: NSRect) {
        guard lifted || ghost else { return }
        let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 12, yRadius: 12)
        if lifted {
            ChartTooltipView.fill.setFill()
            path.fill()
            FanitoPalette.panelLine.setStroke()
            path.lineWidth = 0.5
        } else {
            FanitoPalette.foreground.opacity(0.28).setStroke()
            path.setLineDash([4, 3], count: 2, phase: 0)
        }
        path.stroke()
    }

    private func updateHeader() {
        let snapshot = monitor.snapshot
        let reading: SystemReading
        let help: String
        let name: String
        switch id {
        case .cpu:
            name = "CPU"
            let load = PanelFormat.percent(snapshot.cpu.total)
            // 频率取最快那类核心（超级核或性能核）的平均
            if let kind = Set(snapshot.host.coreKinds.values).min(),
               let frequency = snapshot.cpuFrequency?.average(of: snapshot.host.clusters(of: kind)) {
                reading = .frequency(load: load, frequency: PanelFormat.frequency(frequency.megahertz),
                                     tint: snapshot.thermalPressure?.tint)
                help = "Total CPU time currently used across all cores, and the current average frequency of the fastest cores."
            } else {
                reading = .metric(load)
                help = "Total CPU time currently used across all cores."
            }
        case .memory:
            name = "Memory"
            let memory = snapshot.memory
            let used = PanelFormat.capacity(Int64(clamping: memory.usedBytes), style: .memory)
            let total = PanelFormat.capacity(Int64(clamping: memory.totalBytes), style: .memory)
            reading = .metric("\(used) / \(total)", warning: memory.pressure == .warning || memory.pressure == .critical)
            help = "Used and total physical memory."
        case .gpu:
            name = "GPU"
            reading = .metric(snapshot.gpu.utilizationPercent.map(PanelFormat.percent) ?? "—")
            help = "Current overall GPU utilization reported by macOS."
        case .network:
            name = "Network"
            reading = .network(download: PanelFormat.rate(snapshot.network.downloadBytesPerSecond, showPerSecond: false),
                               upload: PanelFormat.rate(snapshot.network.uploadBytesPerSecond, showPerSecond: false))
            help = "Current network download and upload rates."
        case .storage:
            name = "Storage"
            if let volume = snapshot.volumes.first(where: { $0.mountPath == "/" }) ?? snapshot.volumes.first {
                reading = .metric("\(PanelFormat.capacity(volume.usedBytes)) / \(PanelFormat.capacity(volume.totalBytes))")
                help = FanitoLocalization.format("Used and total space on %@.", volume.mountPath)
            } else {
                reading = .metric("—")
                help = "No mounted volumes"
            }
        case .power:
            name = "Power"
            let charge = snapshot.power.batteryPercent.map(PanelFormat.percent) ?? FanitoLocalization.string("No Battery")
            reading = .power(charge, plugged: snapshot.power.isExternalPowerConnected)
            help = "Current battery charge level. “No Battery” is shown on desktop Macs."
        }
        let localizedTitle = FanitoLocalization.string(name)
        if title.stringValue != localizedTitle {
            title.stringValue = localizedTitle
            title.sizeToFit()
            title.setFrameOrigin(NSPoint(x: 30, y: 17.5 - title.frame.height / 2))
            setAccessibilityLabel(localizedTitle)
        }
        if value.rootView != reading {
            value.rootView = reading
            value.setFrameSize(value.intrinsicContentSize)
            value.setFrameOrigin(NSPoint(x: bounds.width - 10 - value.frame.width, y: 17.5 - value.frame.height / 2))
            setAccessibilityValue(reading.description)
        }
        title.isHidden = title.frame.maxX + 8 > value.frame.minX
        value.toolTip = FanitoLocalization.string(help)
    }
}

private enum SystemReading: View, Equatable {
    case metric(String, warning: Bool = false)
    /// 占用率 · 频率；降频时频率换成提醒色
    case frequency(load: String, frequency: String, tint: NSColor?)
    case network(download: String, upload: String)
    case power(String, plugged: Bool)

    var description: String {
        switch self {
        case let .metric(text, _), let .power(text, _): text
        case let .frequency(load, frequency, _): "\(load) · \(frequency)"
        case let .network(download, upload): "↓ \(download)  ↑ \(upload)"
        }
    }

    var body: some View {
        Group {
            switch self {
            case let .metric(text, warning):
                metric(text, warning: warning)
            case let .frequency(load, frequency, tint):
                HStack(spacing: 0) {
                    metric(load + " · ")
                    metric(frequency, tint: tint)
                }
            case let .network(download, upload):
                HStack(spacing: 6) {
                    rate("arrow.down", download)
                    rate("arrow.up", upload)
                }
            case let .power(text, plugged):
                HStack(spacing: 2) {
                    if plugged {
                        Image(systemName: "bolt.fill")
                            .font(.system(size: 8))
                            .foregroundStyle(Color(nsColor: FanitoPalette.foregroundTertiary))
                    }
                    metric(text)
                }
            }
        }
        .fixedSize()
        .padding(.horizontal, 2)
    }

    private func rate(_ symbol: String, _ text: String) -> some View {
        HStack(spacing: 1) {
            Image(systemName: symbol)
                .font(.system(size: 9, weight: .bold))
                .foregroundStyle(Color(nsColor: FanitoPalette.foregroundSecondary))
            metric(text)
        }
    }

    private func metric(_ text: String, warning: Bool = false, tint: NSColor? = nil) -> some View {
        let numeric = text.contains(where: \.isNumber)
        let accent = tint ?? (warning ? FanitoPalette.red : nil)
        let primary = accent ?? FanitoPalette.foreground
        let secondary = accent?.opacity(0.7) ?? FanitoPalette.foregroundSecondary
        var styled = AttributedString()
        var run = ""
        var number = false
        func flush() {
            guard !run.isEmpty else { return }
            let font = numeric ? NSFont.fanitoDigits(ofSize: 12, weight: .semibold) : .fanito(ofSize: 12, weight: .semibold)
            var part = AttributedString(run)
            part.font = Font(number ? font : NSFont.fanito(ofSize: 11))
            part.foregroundColor = Color(nsColor: number ? primary : secondary)
            styled += part
            run = ""
        }
        for character in text {
            let digit = !numeric || character.isNumber || character == "." || character == ","
            if number != digit { flush() }
            number = digit
            run.append(character)
        }
        flush()
        return Text(styled).lineLimit(1).fanitoNumericTransition(text)
    }
}

private final class CoreBarsGraphic: NSView {
    private var bars: [CALayer] = []
    override var isFlipped: Bool { true }

    func nearest(to point: CGPoint) -> Int? {
        bars.indices.min { abs(bars[$0].frame.midX - point.x) < abs(bars[$1].frame.midX - point.x) }
    }

    /// frequencies 按逻辑核编号给出所在簇的频率，没有的核提示里不显示频率
    func update(loads: [Double], coreKinds: [Int: CPUCoreKind], frequencies: [Int: CPUFrequency.Cluster],
                tint: NSColor?, cursor: CGPoint?, tip: ChartTooltipView) {
        if bars.count != loads.count {
            wantsLayer = true
            bars.forEach { $0.removeFromSuperlayer() }
            bars = loads.map { _ in
                let bar = CALayer()
                bar.masksToBounds = true
                bar.cornerRadius = 2
                bar.cornerCurve = .continuous
                bar.addSublayer(CALayer())
                layer?.addSublayer(bar)
                return bar
            }
        }
        // 按 超级核 → 性能核 → 能效核 分组，未知类型的核归入性能核
        let kinds = loads.indices.map { coreKinds[$0] ?? .performance }
        let order = loads.indices.sorted { (kinds[$0], $0) < (kinds[$1], $1) }
        let groupStarts = order.indices.filter { $0 == 0 || kinds[order[$0]] != kinds[order[$0 - 1]] }
        let grouped = !coreKinds.isEmpty && groupStarts.count > 1
        let gap: CGFloat = 3
        let gapCount = CGFloat(grouped ? groupStarts.count - 1 : 0)
        let width = max(1, (bounds.width + 2 - gap * gapCount) / CGFloat(max(1, loads.count)) - 2)
        func x(_ i: Int) -> CGFloat {
            let passed = grouped ? groupStarts.filter { $0 <= i && $0 > 0 }.count : 0
            return CGFloat(i) * (width + 2) + CGFloat(passed) * gap
        }
        for (i, bar) in bars.enumerated() {
            bar.frame = CGRect(x: x(i), y: 0, width: width, height: bounds.height)
        }
        let focused = cursor.flatMap(nearest)
        for (i, bar) in bars.enumerated() {
            let load = loads[order[i]]
            let selected = i == focused
            let opacity = selected ? 1 : (0.35 + load / 140) * (focused != nil ? 0.45 : 1)
            bar.backgroundColor = (selected ? FanitoPalette.foreground.opacity(0.32) : FanitoPalette.track).cgColor
            let height = bounds.height * min(1, max(0, load / 100))
            bar.sublayers?.first?.frame = CGRect(x: 0, y: bounds.height - height, width: width, height: height)
            bar.sublayers?.first?.backgroundColor = FanitoPalette.foreground.opacity(min(1, opacity)).cgColor
        }
        guard let i = focused else { tip.removeFromSuperview(); return }
        let name: String
        if !grouped {
            name = FanitoLocalization.format("Core %@", String(i + 1))
        } else {
            let start = groupStarts.last { $0 <= i } ?? 0
            let format: String
            switch kinds[order[i]] {
            case .superCore: format = "Super core %d"
            case .performance: format = "Performance core %d"
            case .efficiency: format = "Efficiency core %d"
            }
            name = FanitoLocalization.format(format, i - start + 1)
        }
        var rows: [ChartTooltip.Row] = [.init(name: name, value: PanelFormat.percent(loads[order[i]]))]
        if let cluster = frequencies[order[i]] {
            rows.append(.init(name: FanitoLocalization.string("Frequency"), value: PanelFormat.frequency(cluster.megahertz), tint: tint))
            rows.append(.init(name: FanitoLocalization.string("Max"), value: PanelFormat.frequency(cluster.maxMegahertz)))
        }
        let tooltip = ChartTooltip(rows: rows)
        tip.show(tooltip, in: self, at: CGPoint(x: x(i) + width / 2, y: 0), width: bounds.width)
    }
}

final class MemoryCellsGraphic: NSView {
    override var isFlipped: Bool { true }
    private static let columns = 16
    private static let gap: CGFloat = 2
    private static let opacities: [Double] = [0.85, 0.5, 0.28]
    private var cells: [CALayer] = []

    static func cellIndex(at location: CGPoint, in size: CGSize) -> Int {
        let column = min(columns - 1, max(0, Int(location.x * CGFloat(columns) / (size.width + gap))))
        return column * 2 + (location.y < size.height / 2 ? 0 : 1)
    }

    func update(memory: MemoryUsage, cursor: CGPoint?, tip: ChartTooltipView) {
        let total = Double(max(1, memory.totalBytes))
        let wired = memory.wiredBytes
        let compressed = memory.compressedBytes
        let apps = memory.usedBytes > wired + compressed ? memory.usedBytes - wired - compressed : 0
        let ends = [apps, apps + wired, apps + wired + compressed].map { Int((Double($0) / total * 32).rounded()) }
        func kind(_ index: Int) -> Int? { ends.firstIndex { index < $0 } }
        let hovered = cursor.map { Self.cellIndex(at: $0, in: bounds.size) }
        let selected = hovered.flatMap(kind)
        let width = (bounds.width + Self.gap) / CGFloat(Self.columns) - Self.gap
        if cells.isEmpty {
            wantsLayer = true
            cells = (0..<(Self.columns * 2)).map { index in
                let cell = CALayer()
                cell.cornerRadius = 2.5
                cell.cornerCurve = .continuous
                cell.frame = CGRect(x: CGFloat(index / 2) * (width + Self.gap), y: CGFloat(index % 2) * 13, width: width, height: 11)
                layer?.addSublayer(cell)
                return cell
            }
        }
        for (index, cell) in cells.enumerated() {
            let color = kind(index).map {
                FanitoPalette.foreground.opacity(Self.opacities[$0] + ($0 == selected ? 0.15 : 0))
            } ?? FanitoPalette.track
            cell.backgroundColor = color.cgColor
        }
        guard let hovered else { tip.removeFromSuperview(); return }
        let tooltip = ChartTooltip(
            title: FanitoLocalization.format("%@ of %@ used", PanelFormat.bytes(memory.usedBytes), PanelFormat.bytes(memory.totalBytes)),
            rows: [
                .init(name: FanitoLocalization.string("App memory"), value: PanelFormat.bytes(apps), isEmphasized: selected == 0),
                .init(name: FanitoLocalization.string("Wired memory"), value: PanelFormat.bytes(wired), isEmphasized: selected == 1),
                .init(name: FanitoLocalization.string("Compressed"), value: PanelFormat.bytes(compressed), isEmphasized: selected == 2),
            ])
        let x = CGFloat(hovered / 2) * (width + Self.gap) + width / 2
        tip.show(tooltip, in: self, at: CGPoint(x: x, y: 0), width: bounds.width)
    }
}
