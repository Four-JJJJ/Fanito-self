import AppKit

/// 温度图的时间范围
private enum TemperatureRange: TimeInterval, CaseIterable {
    case tenMinutes = 600
    case thirtyMinutes = 1800
    case oneHour = 3600

    var title: String {
        switch self {
        case .tenMinutes: FanitoLocalization.string("10m")
        case .thirtyMinutes: FanitoLocalization.string("30m")
        case .oneHour: FanitoLocalization.string("1h")
        }
    }
}

/// 四条温度线用同一种灰，靠深浅、粗细和虚线区分
private enum TemperatureSeries: CaseIterable {
    case cpu, gpu, ssd, battery

    var title: String {
        switch self {
        case .cpu: "CPU"
        case .gpu: "GPU"
        case .ssd: "SSD"
        case .battery: FanitoLocalization.string("Battery")
        }
    }

    var opacity: Double {
        switch self {
        case .cpu: 0.95
        case .gpu: 0.6
        case .ssd, .battery: 0.42
        }
    }

    var lineWidth: CGFloat {
        switch self {
        case .cpu: 2
        case .gpu, .battery: 1.6
        case .ssd: 1.4
        }
    }

    var dash: [CGFloat] {
        switch self {
        case .cpu, .gpu: []
        case .ssd: [4, 3]
        case .battery: [0.1, 3.2]
        }
    }

    var value: (SystemMonitor.ThermalSample) -> Double? {
        switch self {
        case .cpu: { $0.cpu }
        case .gpu: { $0.gpu }
        case .ssd: { $0.ssd }
        case .battery: { $0.battery }
        }
    }

    var color: NSColor { FanitoPalette.foreground.opacity(opacity) }

    func stroke(_ path: CGPath, in context: CGContext) {
        context.setStrokeColor(color.cgColor)
        context.setLineWidth(lineWidth)
        context.setLineCap(.round)
        context.setLineJoin(.round)
        context.setLineDash(phase: 0, lengths: dash)
        context.addPath(path)
        context.strokePath()
    }
}

private enum ThermalChart {
    struct Data {
        let start: Date
        let window: TimeInterval
        let startLabel: String
        let middleLabel: String
        /// 每格样本的平均时间（距 start 的秒数），点按真实时间摆，新数据进来整条线跟着左移
        let times: [Double?]
        let lines: [(TemperatureSeries, [Double?])]
        let binSeconds: TimeInterval
        /// 第一格起点距 start 的秒数（≤ 0）
        let binOrigin: TimeInterval
        let fans: [Double?]
        let fanPercents: [Double?]
        let fanSeconds: TimeInterval
        let fanOrigin: TimeInterval
        let peak: Double?
        let hasBattery: Bool
        let hasTemperature: Bool
        let hasFans: Bool
        let domain: ClosedRange<Double>
        let ticks: [Double]
    }

    private static let timeAxisFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "H:mm"
        return formatter
    }()

    /// 单遍遍历历史样本同时完成 4 条温度线、风扇转速、风扇百分比、峰值、值域和坐标刻度计算
    static func build(
        history: [SystemMonitor.ThermalSample],
        range: TemperatureRange,
        lineBinCount: Int,
        fanColumnCount: Int
    ) -> Data {
        let end = history.last?.date ?? Date()
        let windowDuration = range.rawValue
        let start = end.addingTimeInterval(-windowDuration)
        let middle = start.addingTimeInterval(windowDuration / 2)
        // 格子按绝对时间对齐：曲线每秒随最新样本平移，旧样本留在原来的格子里，不会隔几秒重新划分、整体跳一格
        let startEpoch = start.timeIntervalSince1970
        let binSeconds = windowDuration / Double(lineBinCount)
        let firstBin = floor(startEpoch / binSeconds)
        let binCount = Int(floor(end.timeIntervalSince1970 / binSeconds) - firstBin) + 1
        let fanSeconds = windowDuration / Double(fanColumnCount)
        let firstColumn = floor(startEpoch / fanSeconds)
        let columnCount = Int(floor(end.timeIntervalSince1970 / fanSeconds) - firstColumn) + 1

        var timeSums = [Double](repeating: 0, count: binCount)
        var timeCounts = [Int](repeating: 0, count: binCount)
        var cpuSums = [Double](repeating: 0, count: binCount)
        var cpuCounts = [Int](repeating: 0, count: binCount)
        var gpuSums = [Double](repeating: 0, count: binCount)
        var gpuCounts = [Int](repeating: 0, count: binCount)
        var ssdSums = [Double](repeating: 0, count: binCount)
        var ssdCounts = [Int](repeating: 0, count: binCount)
        var batSums = [Double](repeating: 0, count: binCount)
        var batCounts = [Int](repeating: 0, count: binCount)

        var fanRPMSums = [Double](repeating: 0, count: columnCount)
        var fanRPMCounts = [Int](repeating: 0, count: columnCount)
        var fanPctSums = [Double](repeating: 0, count: columnCount)
        var fanPctCounts = [Int](repeating: 0, count: columnCount)

        var hasBattery = false
        var peak: Double?

        for sample in history {
            if sample.battery != nil { hasBattery = true }
            let offset = sample.date.timeIntervalSince(start)
            guard offset >= 0 else { continue }

            if let p = sample.peak {
                peak = peak.map { max($0, p) } ?? p
            }

            let epoch = sample.date.timeIntervalSince1970
            let lineIdx = min(binCount - 1, max(0, Int(floor(epoch / binSeconds) - firstBin)))
            timeSums[lineIdx] += offset
            timeCounts[lineIdx] += 1
            if let v = sample.cpu, v.isFinite { cpuSums[lineIdx] += v; cpuCounts[lineIdx] += 1 }
            if let v = sample.gpu, v.isFinite { gpuSums[lineIdx] += v; gpuCounts[lineIdx] += 1 }
            if let v = sample.ssd, v.isFinite { ssdSums[lineIdx] += v; ssdCounts[lineIdx] += 1 }
            if let v = sample.battery, v.isFinite { batSums[lineIdx] += v; batCounts[lineIdx] += 1 }

            let fanIdx = min(columnCount - 1, max(0, Int(floor(epoch / fanSeconds) - firstColumn)))
            if !sample.fanRPM.isEmpty {
                var sum = 0.0
                for rpm in sample.fanRPM { sum += rpm }
                let avg = sum / Double(sample.fanRPM.count)
                if avg.isFinite {
                    fanRPMSums[fanIdx] += avg
                    fanRPMCounts[fanIdx] += 1
                }
            }
            if let pct = sample.fanPercent, pct.isFinite {
                fanPctSums[fanIdx] += pct
                fanPctCounts[fanIdx] += 1
            }
        }

        var minTemp = Double.infinity
        var maxTemp = -Double.infinity
        func finalizeBins(_ sums: [Double], _ counts: [Int], trackRange: Bool) -> [Double?] {
            var out = [Double?](repeating: nil, count: sums.count)
            for i in 0..<sums.count where counts[i] > 0 {
                let v = sums[i] / Double(counts[i])
                out[i] = v
                if trackRange {
                    if v < minTemp { minTemp = v }
                    if v > maxTemp { maxTemp = v }
                }
            }
            return out
        }

        let times = finalizeBins(timeSums, timeCounts, trackRange: false)
        let cpuLine = finalizeBins(cpuSums, cpuCounts, trackRange: true)
        let gpuLine = finalizeBins(gpuSums, gpuCounts, trackRange: true)
        let ssdLine = finalizeBins(ssdSums, ssdCounts, trackRange: true)
        let batLine = finalizeBins(batSums, batCounts, trackRange: true)
        let fanLine = finalizeBins(fanRPMSums, fanRPMCounts, trackRange: false)
        let fanPctLine = finalizeBins(fanPctSums, fanPctCounts, trackRange: false)

        let hasTemperature = minTemp.isFinite && maxTemp.isFinite
        let hasFans = fanPctCounts.contains { $0 > 0 }
        let domain = Self.domain(low: hasTemperature ? minTemp : nil, high: hasTemperature ? maxTemp : nil)
        let ticks = Self.ticks(in: domain)

        return Data(
            start: start,
            window: windowDuration,
            startLabel: timeAxisFormatter.string(from: start),
            middleLabel: timeAxisFormatter.string(from: middle),
            times: times,
            lines: [(.cpu, cpuLine), (.gpu, gpuLine), (.ssd, ssdLine), (.battery, batLine)],
            binSeconds: binSeconds,
            binOrigin: firstBin * binSeconds - startEpoch,
            fans: fanLine,
            fanPercents: fanPctLine,
            fanSeconds: fanSeconds,
            fanOrigin: firstColumn * fanSeconds - startEpoch,
            peak: peak,
            hasBattery: hasBattery,
            hasTemperature: hasTemperature,
            hasFans: hasFans,
            domain: domain,
            ticks: ticks
        )
    }

    private static func domain(low: Double?, high: Double?) -> ClosedRange<Double> {
        guard let low, let high else { return 30...70 }
        let lower = ((low - 2) / 5).rounded(.down) * 5
        var upper = ((high + 2) / 5).rounded(.up) * 5
        if upper - lower < 20 { upper = lower + 20 }
        return lower...upper
    }

    private static func ticks(in domain: ClosedRange<Double>) -> [Double] {
        let span = domain.upperBound - domain.lowerBound
        let step = [5.0, 10, 20, 25, 50].first { span / $0 <= 4 } ?? 50
        var tick = (domain.lowerBound / step).rounded(.up) * step
        var result: [Double] = []
        while tick <= domain.upperBound {
            result.append(tick)
            tick += step
        }
        return result
    }
}

final class TemperatureSection: NSView {
    override var isFlipped: Bool { true }

    private let monitor: SystemMonitor
    private var range = TemperatureRange.tenMinutes
    private static let axisWidth: CGFloat = 30
    private static let plotHeight: CGFloat = 88
    private static let fanColumnCount = 48
    private static let lineBinCount = 120
    private var plot: CGRect { CGRect(x: 0, y: 50, width: bounds.width - Self.axisWidth, height: Self.plotHeight) }
    private var bars: CGRect { CGRect(x: 0, y: plot.maxY + 11, width: plot.width, height: 26) }
    private var step: CGFloat { (plot.width + 2) / CGFloat(Self.fanColumnCount) }

    /// 仅在采样版本或区间变化时重新分桶，悬停不遍历历史。
    private var chart: ThermalChart.Data?
    private var revision: UInt64?
    private var language: AppLanguage?
    private var unit = TemperatureUnit.current
    private let picker = PanelSegments(style: .range)
    private let title = NSTextField(labelWithString: "")
    private let peakLabel = NSTextField(labelWithString: "")
    private let peakValue = NumericLabel(font: .fanitoDigits(ofSize: 12, weight: .semibold))
    private let waitingLabel = NSTextField(labelWithString: "")
    private let fansLabel = NSTextField(labelWithString: "")
    private let legend = TemperatureSeries.allCases.map { _ in
        (name: NSTextField(labelWithString: ""), value: NumericLabel(font: .fanitoDigits(ofSize: 12, weight: .semibold)))
    }
    private let tip = ChartTooltipView(frame: .zero)
    private let cursor = ThermalCursor(frame: .zero)
    private let pressureDot = ThrottleDot(frame: NSRect(x: 0, y: 0, width: 20, height: 20))
    private let pressureLabel = NSTextField(labelWithString: "")
    /// 指针横坐标；数据每秒左移，按它重新找指针下的那一格
    private var hoverX: CGFloat?
    private var fanHoverX: CGFloat?
    private var hoveredTempIndex: Int?
    private var fanHover: Int?

    init(monitor: SystemMonitor) {
        self.monitor = monitor
        super.init(frame: CGRect(x: 0, y: 0, width: 368, height: 193))
        wantsLayer = true
        postsFrameChangedNotifications = true
        title.font = .fanito(ofSize: 13, weight: .semibold)
        title.textColor = FanitoPalette.foreground
        peakLabel.font = .fanitoDigits(ofSize: 12, weight: .regular)
        peakLabel.textColor = FanitoPalette.foregroundSecondary
        waitingLabel.font = .fanito(ofSize: 11)
        waitingLabel.textColor = FanitoPalette.foregroundTertiary
        waitingLabel.alignment = .center
        fansLabel.font = .fanito(ofSize: 10)
        fansLabel.textColor = FanitoPalette.foregroundTertiary
        addSubview(title)
        addSubview(peakLabel)
        addSubview(peakValue)
        addSubview(waitingLabel)
        addSubview(fansLabel)
        addSubview(pressureDot)
        addSubview(pressureLabel)
        addSubview(picker)
        for pair in legend {
            pair.name.font = peakLabel.font
            pair.name.textColor = peakLabel.textColor
            addSubview(pair.name)
            addSubview(pair.value)
        }
        addSubview(cursor)
        cursor.wantsLayer = true
        cursor.isHidden = true
        picker.onSelect = { [weak self] index in
            guard let self else { return }
            let option = TemperatureRange.allCases[index]
            guard option != range else { return }
            range = option
            revision = nil
            refresh(active: true)
        }
        addTrackingArea(NSTrackingArea(
            rect: .zero, options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect],
            owner: self, userInfo: nil
        ))
        refresh(active: true)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func refresh(active: Bool) {
        guard active else {
            clearHover()
            pressureDot.stop()
            return
        }
        let localized = FanitoLocalization.currentLanguage
        let selectedUnit = TemperatureUnit.current
        guard revision != monitor.thermalRevision || language != localized || unit != selectedUnit else {
            layoutPressure()
            return
        }
        unit = selectedUnit
        if revision == nil || language != localized { updateTitles() }
        if revision != monitor.thermalRevision {
            chart = ThermalChart.build(
                history: monitor.thermalHistory, range: range,
                lineBinCount: Self.lineBinCount, fanColumnCount: Self.fanColumnCount
            )
            revision = monitor.thermalRevision
        }
        guard let chart else { return }
        language = localized
        let isWaiting = !chart.hasTemperature && !chart.hasFans
        let height = isWaiting ? 193 : (chart.hasFans ? bars.maxY : plot.maxY + 3) + 16
        if frame.height != height { setFrameSize(NSSize(width: frame.width, height: height)) }
        fansLabel.isHidden = !chart.hasFans
        waitingLabel.isHidden = chart.hasTemperature
        if !chart.hasTemperature {
            waitingLabel.stringValue = FanitoLocalization.string(chart.hasFans ? "Waiting for temperature readings" : "Waiting for sensors")
            let y = chart.hasFans ? plot.midY : (45 + bounds.height) / 2
            waitingLabel.frame = CGRect(x: 0, y: y - 7, width: bounds.width, height: 14)
        }
        peakLabel.isHidden = chart.peak == nil
        peakValue.isHidden = chart.peak == nil
        if let peak = chart.peak {
            peakValue.setNumericText(PanelFormat.degrees(peak, unit: unit, showUnit: true))
            place(peakValue, x: peakLabel.frame.maxX - 2 + 4, centerY: 12.5)
        }
        layoutPressure()
        updateLegend(latest: monitor.thermalHistory.last, hasBattery: chart.hasBattery)
        updateHover()
        needsDisplay = true
    }

    /// 降频状态跟在「最高」后面；文字放不下就换短的，再放不下只留圆点
    private func layoutPressure() {
        let pressure = monitor.snapshot.thermalPressure
        let x = (peakValue.isHidden ? title : peakValue).frame.maxX - 2 + 12
        let limit = picker.frame.minX - 8
        guard let pressure, x + 6 <= limit else {
            pressureDot.isHidden = true
            pressureLabel.isHidden = true
            pressureDot.stop()
            return
        }
        let tint = pressure.tint
        let color = tint ?? FanitoPalette.foregroundTertiary
        let font = NSFont.fanito(ofSize: 12, weight: tint == nil ? .regular : .semibold)
        let texts = pressure == .nominal
            ? [FanitoLocalization.string("No throttling"), FanitoLocalization.string("Normal")]
            : [FanitoLocalization.format("Throttled · %@", pressure.title), FanitoLocalization.string("Throttled")]
        let textX = x + 6 + 5
        let text = texts.first { ceil(($0 as NSString).size(withAttributes: [.font: font]).width) <= limit - textX }
        pressureLabel.isHidden = text == nil
        if let text, text != pressureLabel.stringValue || font != pressureLabel.font || color != pressureLabel.textColor {
            pressureLabel.font = font
            pressureLabel.textColor = color
            pressureLabel.stringValue = text
            pressureLabel.sizeToFit()
        }
        place(pressureLabel, x: textX, centerY: 12.5)
        pressureDot.isHidden = false
        pressureDot.setFrameOrigin(NSPoint(x: x + 3 - pressureDot.frame.width / 2, y: 12.5 - pressureDot.frame.height / 2))
        pressureDot.update(color: tint ?? FanitoPalette.foregroundQuaternary, level: pressure,
                           animated: !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
        let help = pressure == .nominal
            ? FanitoLocalization.string("Thermal pressure is normal, so macOS is not throttling because of heat.")
            : FanitoLocalization.format("Thermal pressure: %@. macOS lowers processor performance under thermal pressure to cool down.", pressure.title)
        pressureLabel.toolTip = help
        pressureDot.toolTip = help
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
        cursor.needsDisplay = true
    }

    private func updateTitles() {
        title.stringValue = FanitoLocalization.string("Temperature")
        peakLabel.stringValue = FanitoLocalization.string("Peak")
        peakLabel.toolTip = FanitoLocalization.string("Highest CPU, GPU, SSD or battery temperature in this time range.")
        peakValue.toolTip = peakLabel.toolTip
        // 右侧刻度栏只有约 26pt，俄语全称放不下，词表给了缩写；英文没有缩写，键本身更长，仍用全称
        let fans = FanitoLocalization.string("Fans"), fansShort = FanitoLocalization.string("Fans (axis label)")
        fansLabel.stringValue = fansShort.count < fans.count ? fansShort : fans
        title.sizeToFit()
        peakLabel.sizeToFit()
        fansLabel.sizeToFit()
        let titleEnd = place(title, x: 0, centerY: 12)
        place(peakLabel, x: titleEnd + 8, centerY: 12.5)
        place(fansLabel, x: plot.maxX + 4, centerY: bars.midY)
        for (index, series) in TemperatureSeries.allCases.enumerated() {
            legend[index].name.stringValue = series.title
            legend[index].name.sizeToFit()
        }
        let options = TemperatureRange.allCases
        picker.update(titles: options.map(\.title), selected: options.firstIndex(of: range) ?? 0)
        picker.setFrameOrigin(CGPoint(x: bounds.width - picker.frame.width, y: 1))
    }

    private func updateLegend(latest: SystemMonitor.ThermalSample?, hasBattery: Bool) {
        var itemWidths: CGFloat = 0
        for (index, series) in TemperatureSeries.allCases.enumerated() {
            let (name, value) = legend[index]
            name.isHidden = series == .battery && !hasBattery
            value.isHidden = name.isHidden
            guard !name.isHidden else { continue }
            let degrees: Double?
            if series == .ssd {
                let drive = monitor.snapshot.driveHealth
                degrees = drive.temperatureIsStale ? nil : drive.temperatureCelsius.flatMap { $0.isFinite ? $0 : nil }
            } else {
                degrees = latest.flatMap(series.value)
            }
            value.setNumericText(degrees.map { PanelFormat.degrees($0, unit: unit) } ?? "—")
            name.alphaValue = degrees == nil ? 0.45 : 1
            value.alphaValue = name.alphaValue
            itemWidths += 14 + 5 + (name.frame.width - 4) + 5 + (value.frame.width - 4)
        }
        let gap = min(14, floor((bounds.width - itemWidths) / (hasBattery ? 3 : 2)))
        var x: CGFloat = 0
        for (name, value) in legend where !name.isHidden {
            let nameEnd = place(name, x: x + 19, centerY: 37.5)
            x = place(value, x: nameEnd + 5, centerY: 37.5) + gap
        }
    }

    /// NSTextField 左右各有 2pt 内边距，间距按可见文字边缘计算。
    @discardableResult
    private func place(_ label: NSView, x: CGFloat, centerY: CGFloat) -> CGFloat {
        label.setFrameOrigin(CGPoint(x: x - 2, y: centerY - label.frame.height / 2))
        return label.frame.maxX - 2
    }

    // MARK: 温度曲线与风扇转速柱

    override func draw(_ dirtyRect: NSRect) {
        guard let chart, let context = NSGraphicsContext.current?.cgContext else { return }
        if dirtyRect.minY < plot.maxY + 6 {
            context.saveGState()
            for (index, series) in TemperatureSeries.allCases.enumerated() {
                let name = legend[index].name
                guard !name.isHidden else { continue }
                let path = CGMutablePath()
                path.move(to: CGPoint(x: name.frame.minX - 16, y: name.frame.midY))
                path.addLine(to: CGPoint(x: name.frame.minX - 4, y: name.frame.midY))
                context.setAlpha(name.alphaValue)
                series.stroke(path, in: context)
            }
            context.restoreGState()
            if chart.hasTemperature {
                drawTemperature(chart, in: context)
            }
        }
        if chart.hasFans, dirtyRect.intersects(bars) {
            drawFans(chart, in: context)
        }
        if chart.hasTemperature || chart.hasFans {
            let y = bounds.maxY - 6
            drawText(chart.startLabel, x: 0, y: y)
            drawText(chart.middleLabel, x: plot.midX, y: y, anchor: 0.5)
            drawText(FanitoLocalization.string("Now"), x: plot.maxX, y: y, anchor: 1)
        }
    }

    private func drawText(_ text: String, x: CGFloat, y: CGFloat, anchor: CGFloat = 0) {
        let string = NSAttributedString(string: text, attributes: [
            .font: NSFont.fanitoDigits(ofSize: 10, weight: .regular),
            .foregroundColor: FanitoPalette.foregroundTertiary
        ])
        let extent = string.size()
        string.draw(at: CGPoint(x: x - anchor * extent.width, y: y - extent.height / 2))
    }

    private func drawTemperature(_ chart: ThermalChart.Data, in context: CGContext) {
        context.saveGState()
        context.setStrokeColor(FanitoPalette.line.cgColor)
        context.setLineWidth(1)
        for tick in chart.ticks {
            let y = Self.yPosition(tick, domain: chart.domain, in: plot)
            context.move(to: CGPoint(x: 0, y: y))
            context.addLine(to: CGPoint(x: plot.maxX, y: y))
        }
        context.strokePath()
        for tick in chart.ticks {
            let y = Self.yPosition(tick, domain: chart.domain, in: plot)
            drawText(PanelFormat.degrees(tick, unit: unit), x: plot.maxX + 4, y: y)
        }
        // 淡色先画，CPU 留在最上层
        for (series, values) in chart.lines.reversed() {
            let runs = Self.points(values, times: chart.times, window: chart.window, domain: chart.domain, in: plot)
            if !runs.isEmpty { series.stroke(Self.smoothPath(runs), in: context) }
        }
        if let last = chart.lines[0].1.last, let value = last, let time = chart.times.last ?? nil {
            let y = Self.yPosition(value, domain: chart.domain, in: plot)
            context.setFillColor(TemperatureSeries.cpu.color.cgColor)
            context.fillEllipse(in: CGRect(x: lineX(time, in: chart) - 3, y: y - 3, width: 6, height: 6))
        }
        context.restoreGState()
    }

    private func drawFans(_ chart: ThermalChart.Data, in context: CGContext) {
        let values = chart.fanPercents
        let highlighted = fanHover.flatMap { values[$0] == nil ? nil : $0 }
        context.saveGState()
        // 柱子跟曲线一起每秒左移，两头滑出、滑入的半根柱子裁在曲线宽度里
        context.clip(to: CGRect(x: plot.minX, y: bars.minY, width: plot.width, height: bars.height))
        for (index, percent) in values.enumerated() {
            guard let percent else { continue }
            let fraction = min(1, max(0, percent / 100))
            let height = max(2, fraction * bars.height)
            let rect = CGRect(x: columnX(index, in: chart), y: bars.maxY - height, width: step - 2, height: height)
            let opacity = index == highlighted ? 1 : (0.2 + 0.72 * fraction) * (highlighted == nil ? 1 : 0.45)
            context.setFillColor(FanitoPalette.foreground.opacity(opacity).cgColor)
            context.addPath(CGPath(roundedRect: rect, cornerWidth: 1.5, cornerHeight: 1.5, transform: nil))
            context.fillPath()
        }
        context.restoreGState()
    }

    private func lineX(_ time: TimeInterval, in chart: ThermalChart.Data) -> CGFloat {
        plot.minX + CGFloat(time / chart.window) * plot.width
    }

    private func columnX(_ index: Int, in chart: ThermalChart.Data) -> CGFloat {
        CGFloat((chart.fanOrigin + Double(index) * chart.fanSeconds) / chart.window) * (plot.width + 2)
    }

    /// 指针下那一格；没有读数的格子不出浮层
    private func lineIndex(at x: CGFloat, in chart: ThermalChart.Data) -> Int? {
        let time = Double(min(1, max(0, x / plot.width))) * chart.window
        let index = Int(floor((time - chart.binOrigin) / chart.binSeconds))
        guard chart.times.indices.contains(index), chart.times[index] != nil,
              chart.lines.contains(where: { $0.1[index] != nil }) else { return nil }
        return index
    }

    private func fanIndex(at x: CGFloat, in chart: ThermalChart.Data) -> Int? {
        let time = Double(x / (plot.width + 2)) * chart.window
        let index = Int(floor((time - chart.fanOrigin) / chart.fanSeconds))
        return chart.fanPercents.indices.contains(index) ? index : nil
    }

    // MARK: 悬停

    override func mouseEntered(with event: NSEvent) { mouseMoved(with: event) }
    override func mouseExited(with event: NSEvent) { clearHover() }

    override func mouseMoved(with event: NSEvent) {
        guard let chart else { return }
        let location = convert(event.locationInWindow, from: nil)
        let onLines = chart.hasTemperature && (plot.minY - 3...plot.maxY + 3).contains(location.y)
        hoverX = onLines ? location.x : nil
        fanHoverX = !onLines && chart.hasFans && bars.contains(location) ? location.x : nil
        let temp = hoverX.flatMap { lineIndex(at: $0, in: chart) }
        let fan = fanHoverX.flatMap { fanIndex(at: $0, in: chart) }
        guard temp != hoveredTempIndex || fan != fanHover else { return }
        updateHover()
    }

    private func clearHover() {
        if fanHover != nil { setNeedsDisplay(bars) }
        hoverX = nil
        fanHoverX = nil
        hoveredTempIndex = nil
        fanHover = nil
        cursor.isHidden = true
        tip.removeFromSuperview()
    }

    private func updateHover() {
        guard let chart else { return }
        let fan = fanHoverX.flatMap { fanIndex(at: $0, in: chart) }
        if fan != fanHover { setNeedsDisplay(bars) }
        fanHover = fan
        hoveredTempIndex = hoverX.flatMap { lineIndex(at: $0, in: chart) }
        if let index = hoveredTempIndex, let time = chart.times[index] {
            let x = lineX(time, in: chart)
            cursor.frame = CGRect(x: x - 3, y: plot.minY - 3, width: 6, height: plot.height + 6)
            cursor.dots = chart.lines.compactMap { series, values in
                guard let value = values[index] else { return nil }
                return (Self.yPosition(value, domain: chart.domain, in: plot) - cursor.frame.minY, series.color)
            }
            cursor.isHidden = false
            let rows = chart.lines.filter { $0.0 != .battery || chart.hasBattery }.map { series, values in
                ChartTooltip.Row(name: series.title, value: values[index].map { PanelFormat.degrees($0, unit: unit, showUnit: true) } ?? "—")
            }
            let tooltip = ChartTooltip(title: ChartTooltip.time(chart.start.addingTimeInterval(time)), rows: rows)
            tip.show(tooltip, in: self, at: CGPoint(x: x, y: plot.maxY), width: plot.width)
            let origin = x < plot.midX ? x + 8 : x - tip.frame.width - 8
            tip.setFrameOrigin(CGPoint(x: origin, y: plot.minY + 1))
            return
        }
        cursor.isHidden = true
        if let index = fanHover, let percent = chart.fanPercents[index] {
            let time = chart.start.addingTimeInterval(chart.fanOrigin + (Double(index) + 0.5) * chart.fanSeconds)
            let tooltip = ChartTooltip(title: ChartTooltip.time(time), rows: [
                .init(name: FanitoLocalization.string("Fans"), value: Self.fanTooltipValue(rpm: chart.fans[index], percent: percent))
            ])
            let point = CGPoint(x: columnX(index, in: chart) + (step - 2) / 2, y: bars.minY)
            tip.show(tooltip, in: self, at: point, width: plot.width)
        } else {
            // 空档不出浮层，保留指针位置，下一次采样填入后可直接显示。
            tip.removeFromSuperview()
        }
    }

    /// 浮层写「2148 rpm · 20%」
    private static func fanTooltipValue(rpm: Double?, percent: Double?) -> String {
        [rpm.map { "\(PanelFormat.rpm($0)) rpm" }, percent.map(PanelFormat.percent)]
            .compactMap { $0 }
            .joined(separator: " · ")
    }

    /// 把一条序列拆成连续的点段；缺得太久（睡眠、重启）就断开
    private static func points(
        _ values: [Double?], times: [Double?], window: TimeInterval, domain: ClosedRange<Double>, in plot: CGRect
    ) -> [[CGPoint]] {
        var runs: [[CGPoint]] = []
        var current: [CGPoint] = []
        var lastIndex: Int?
        for (index, value) in values.enumerated() {
            guard let value, let time = times[index] else { continue }
            if let lastIndex, index - lastIndex > 3, !current.isEmpty {
                runs.append(current)
                current = []
            }
            let x = plot.minX + CGFloat(time / window) * plot.width
            current.append(CGPoint(x: x, y: Self.yPosition(value, domain: domain, in: plot)))
            lastIndex = index
        }
        if !current.isEmpty { runs.append(current) }
        return runs
    }

    // MARK: 坐标与曲线

    private static func yPosition(_ value: Double, domain: ClosedRange<Double>, in plot: CGRect) -> CGFloat {
        let clamped = min(domain.upperBound, max(domain.lowerBound, value))
        let fraction = (clamped - domain.lowerBound) / (domain.upperBound - domain.lowerBound)
        return plot.maxY - CGFloat(fraction) * plot.height
    }

    /// 每一段用 Catmull-Rom 转成贝塞尔曲线，让折线更平滑
    private static func smoothPath(_ runs: [[CGPoint]]) -> CGPath {
        let path = CGMutablePath()
        for run in runs {
            guard let first = run.first else { continue }
            path.move(to: first)
            guard run.count > 1 else {
                path.addLine(to: first)
                continue
            }
            for index in 0..<(run.count - 1) {
                let p0 = index > 0 ? run[index - 1] : run[index]
                let p1 = run[index]
                let p2 = run[index + 1]
                let p3 = index + 2 < run.count ? run[index + 2] : p2
                path.addCurve(
                    to: p2,
                    control1: CGPoint(x: p1.x + (p2.x - p0.x) / 6, y: p1.y + (p2.y - p0.y) / 6),
                    control2: CGPoint(x: p2.x - (p3.x - p1.x) / 6, y: p2.y - (p3.y - p1.y) / 6)
                )
            }
        }
        return path
    }
}

/// 指针沿曲线移动时只更新这 6pt 宽的标记层，不反复重画四条折线。
private final class ThermalCursor: NSView {
    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    var dots: [(CGFloat, NSColor)] = [] {
        didSet { needsDisplay = true }
    }

    override func draw(_ dirtyRect: NSRect) {
        for (y, color) in dots {
            color.setFill()
            NSBezierPath(ovalIn: CGRect(x: 0, y: y - 3, width: 6, height: 6)).fill()
        }
        FanitoPalette.foregroundTertiary.opacity(0.7).setFill()
        CGRect(x: 2.5, y: 3, width: 1, height: bounds.height - 6).fill()
    }
}

extension ThermalPressure {
    /// 降频提醒色：中度橙、重度及以上红；正常为 nil
    var tint: NSColor? {
        switch self {
        case .nominal: nil
        case .moderate: FanitoPalette.warning
        case .heavy, .trapping, .sleeping: FanitoPalette.red
        }
    }

    var title: String {
        switch self {
        case .nominal: FanitoLocalization.string("Normal")
        case .moderate: FanitoLocalization.string("Moderate")
        case .heavy: FanitoLocalization.string("Heavy")
        case .trapping: FanitoLocalization.string("Severe")
        case .sleeping: FanitoLocalization.string("Critical")
        }
    }
}

/// 降频状态圆点：降频时同色圆向外扩散，程度越重越急；「减弱动态效果」下改成一圈静止光圈
private final class ThrottleDot: NSView {
    private let dot = CALayer()
    private let halo = CALayer()
    private let rings = [CALayer(), CALayer()]
    private var color: NSColor?
    private var level: ThermalPressure?
    private var isRippling: Bool { rings[0].animation(forKey: "ripple") != nil }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        let center = CGPoint(x: bounds.midX, y: bounds.midY)
        for (layer, size) in [(halo, 12.0), (rings[0], 6), (rings[1], 6), (dot, 6)] {
            layer.bounds = CGRect(x: 0, y: 0, width: size, height: size)
            layer.position = center
            layer.cornerRadius = size / 2
            layer.opacity = layer === dot ? 1 : 0
            self.layer?.addSublayer(layer)
        }
    }

    required init?(coder: NSCoder) { fatalError() }

    func update(color: NSColor, level: ThermalPressure, animated: Bool) {
        let ripple = level != .nominal && animated
        guard color != self.color || level != self.level || ripple != isRippling else { return }
        self.color = color
        self.level = level
        applyColors()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        halo.opacity = level != .nominal && !animated ? 1 : 0
        CATransaction.commit()
        stop()
        guard ripple else { return }
        let duration: CFTimeInterval = level == .moderate ? 2.4 : 1.6
        let now = CACurrentMediaTime()
        // 重度及以上两圈交错
        for (index, ring) in rings.enumerated() where index == 0 || level > .moderate {
            let scale = CABasicAnimation(keyPath: "transform.scale")
            scale.fromValue = 1
            scale.toValue = 2.8
            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = 0.6
            fade.toValue = 0
            let group = CAAnimationGroup()
            group.animations = [scale, fade]
            group.duration = duration
            group.repeatCount = .infinity
            group.timingFunction = CAMediaTimingFunction(controlPoints: 0.16, 0.6, 0.3, 1)
            group.beginTime = ring.convertTime(now, from: nil) + Double(index) * duration / 2
            ring.add(group, forKey: "ripple")
        }
    }

    func stop() {
        rings.forEach { $0.removeAnimation(forKey: "ripple") }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyColors()
    }

    private func applyColors() {
        guard let color else { return }
        effectiveAppearance.performAsCurrentDrawingAppearance {
            dot.backgroundColor = color.cgColor
            rings.forEach { $0.backgroundColor = color.cgColor }
            halo.backgroundColor = color.withAlphaComponent(0.16).cgColor
        }
    }
}
