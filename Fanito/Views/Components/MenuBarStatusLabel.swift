import AppKit
import Combine

final class MenuBarStatusLabel {
    private let monitor: SystemMonitor
    private let button: NSStatusBarButton
    private let overlays = MenuBarStatusOverlays()
    private var subscriptions: Set<AnyCancellable> = []
    private var items: [MenuBarStrip.Item] = []
    private var layoutInfo = MenuBarLayout()
    private var steady = MenuBarSteadyReadings()

    private struct Preferences: Equatable {
        let menu = MenuBarPreferences()
        let language = FanitoLocalization.currentLanguage
        let temperatureUnit = TemperatureUnit.current
        let fontFamily = FanitoFont.family
    }
    private var preferences = Preferences()

    init(monitor: SystemMonitor, button: NSStatusBarButton) {
        self.monitor = monitor
        self.button = button
        button.imagePosition = .imageOnly
        button.imageScaling = .scaleNone
        monitor.feed.$snapshot.sink { [weak self] _ in
            self?.refresh()
        }.store(in: &subscriptions)

        let center = NotificationCenter.default
        center.publisher(for: UserDefaults.didChangeNotification, object: UserDefaults.standard)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                let next = Preferences()
                guard let self, preferences != next else { return }
                preferences = next
                refresh()
            }.store(in: &subscriptions)
        MenuBarMotionPlayback.shared.$isPaused.dropFirst().sink { [weak self] paused in
            self?.updateOverlays(isPaused: paused)
        }.store(in: &subscriptions)
        center.publisher(for: NSApplication.didChangeScreenParametersNotification)
            .merge(with: center.publisher(for: NSWindow.didChangeScreenNotification)
                .filter { [weak button] in ($0.object as? NSWindow) === button?.window })
            .merge(with: NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.activeSpaceDidChangeNotification))
            .sink { [weak self] _ in
                self?.updateOverlays(isPaused: MenuBarMotionPlayback.shared.isPaused)
            }.store(in: &subscriptions)
    }

    private func refresh() {
        let next = MenuBarStrip.Item.visible(preferences.menu, monitor: monitor,
                                            snapshot: steady.stabilized(monitor.snapshot))
        let previous = items
        items = next
        // 改按钮图片会重画所有屏幕的菜单栏副本。仅转速或网速动画变化时只调图层。
        let redraw = !items.elementsEqual(previous, by: { $0.hasSameImage(as: $1) })
        if redraw {
            layoutInfo = MenuBarLayout(next)
            button.image = layoutInfo.image(includesFanIcon: false)
        }
        if redraw || next.map(\.name) != previous.map(\.name) {
            button.setAccessibilityLabel(next.map(\.accessibilityLabel).joined(separator: ", "))
        }
        if redraw || next != previous || (layoutInfo.hasMotion && overlays.needsAttachment) {
            updateOverlays(isPaused: MenuBarMotionPlayback.shared.isPaused)
        }
    }

    var isPointerOverStatusItem: Bool {
        let pointer = NSEvent.mouseLocation
        return MenuBarStatusOverlays.roots(for: button).contains { root in
            root.window?.frame.contains(pointer) == true
        }
    }

    private func updateOverlays(isPaused: Bool) {
        guard layoutInfo.hasMotion else {
            overlays.removeAll()
            return
        }
        overlays.update(button: button, placement: layoutInfo.placement(in: items), isPaused: isPaused)
    }
}

/// 菜单栏与设置里的两种预览共用同一份读数和排版。
final class MenuBarStrip: NSImageView {
    enum Transfer: String {
        case download = "Download", upload = "Upload", read = "Read", write = "Write"
    }

    enum Graphic: Equatable {
        case fan, symbol(String), transfer(Transfer), graph([Double]), bars([Double]), ring(Double), memory(Double)
    }

    struct Part: Equatable {
        let graphic: Graphic?
        let text: String
        var networkRate: Double?
        /// 排版时按这个位数留宽并右对齐，9% 和 10% 的宽度相同。
        var reservedDigits: Int? = nil
    }

    struct Item: Equatable {
        let metric: MenuBarValue
        let name: String
        private let language: AppLanguage
        let parts: [Part]
        let stacked: Bool
        let fontFamily = FanitoFont.family
        let fanTurnsPerSecond: Double?

        /// `snapshot` 传入菜单栏稳定后的读数；默认取 monitor 当前快照，供预览和测试使用。
        static func visible(_ settings: MenuBarPreferences, monitor: SystemMonitor,
                            snapshot: SystemSnapshot? = nil) -> [Item] {
            let visible = settings.visible
            return (visible.isEmpty ? [.fanSpeed] : visible).map { metric in
                Item(metric, style: settings.style(for: metric), fanValue: settings.fan,
                     monitor: monitor, language: FanitoLocalization.currentLanguage, settings: settings, snapshot: snapshot)
            }
        }

        init(
            _ shown: MenuBarValue, style: MenuBarDisplayStyle, fanValue: MenuBarFanValue,
            monitor: SystemMonitor, language: AppLanguage, temperatureUnit: TemperatureUnit = .current,
            settings: MenuBarPreferences? = nil, preview: Bool = false, snapshot: SystemSnapshot? = nil
        ) {
            metric = shown
            stacked = shown == .network && style == .stacked
            self.language = language
            name = shown.title(language: language)
            let snapshot = snapshot ?? monitor.snapshot
            let rpm = fanValue.rpm(of: snapshot.power.fans)
            let fanOnly = !preview && settings?.enabled.isEmpty == true
            if fanOnly {
                parts = [Part(graphic: .fan, text: "")]
            } else {
                parts = Self.readings(shown, style: style, snapshot: snapshot, rpm: rpm,
                                      settings: settings, temperatureUnit: temperatureUnit,
                                      history: { Self.history(shown, fanValue: fanValue, monitor: monitor) })
            }
            fanTurnsPerSecond = parts.first?.graphic == .fan ? MenuBarFanSpeed.turnsPerSecond(rpm: rpm ?? 0) : nil
        }

        var value: String {
            parts.map { part in
                switch part.graphic {
                case let .transfer(direction): FanitoLocalization.string(direction.rawValue, language: language) + " " + part.text
                default: part.text
                }
            }.joined(separator: "  ")
        }

        var accessibilityLabel: String { "\(name) \(value)" }

        func hasSameImage(as other: Item?) -> Bool {
            guard let other, fontFamily == other.fontFamily, metric == other.metric, stacked == other.stacked else { return false }
            return parts.elementsEqual(other.parts) { $0.graphic == $1.graphic && $0.text == $1.text }
        }

        private static func readings(
            _ metric: MenuBarValue, style: MenuBarDisplayStyle, snapshot: SystemSnapshot, rpm: Double?,
            settings: MenuBarPreferences?, temperatureUnit: TemperatureUnit, history: () -> [Double]
        ) -> [Part] {
            let useFan = metric == .fanSpeed || (metric == .temperature && settings?.enabled.contains(.fanSpeed) != true)
            var graphic: Graphic? = style == .iconValue ? (useFan ? .fan : .symbol(metric.symbol)) : nil
            var text = "—"
            // 转速四位、温度 / 功耗 / 占用两位，数字右对齐并按这个位数留宽。
            var reservedDigits: Int? = switch metric {
            case .fanSpeed: 4
            case .temperature, .power, .cpu, .gpu: 2
            case .memory, .storage: nil
            case .network, .disk: nil
            }
            switch metric {
            case .fanSpeed, .power, .temperature:
                if style == .graphValue { graphic = .graph(history()) }
                if metric == .fanSpeed, let rpm {
                    text = PanelFormat.rpm(rpm) + (style == .value ? " rpm" : "")
                } else if metric == .power, let watts = snapshot.power.systemLoadWatts {
                    text = "\(Int(watts.rounded())) W"
                } else if metric == .temperature,
                          let degrees = hotterChip(snapshot.power.cpuTemperatureCelsius, snapshot.power.gpuTemperatureCelsius) {
                    text = PanelFormat.degrees(degrees, unit: temperatureUnit, showUnit: true)
                }
            case .cpu, .gpu:
                let cpu = snapshot.cpu
                let cpuPercent = snapshot.didSampleCPU && cpu.isAvailable ? cpu.total : nil
                let percent = metric == .cpu ? cpuPercent : snapshot.gpu.utilizationPercent
                if let percent {
                    text = PanelFormat.percent(percent)
                    if style == .graphValue {
                        graphic = .bars(metric == .cpu ? cpu.perCore : history())
                    }
                }
            case .memory, .storage:
                let memory = snapshot.memory
                let volume = snapshot.volumes.first { $0.mountPath == "/" }
                let ram = metric == .memory
                let total = ram ? Int64(clamping: memory.totalBytes) : volume?.totalBytes ?? 0
                guard total > 0 else { break }
                let used = ram ? Int64(clamping: memory.usedBytes) : volume?.usedBytes ?? 0
                let fraction = Double(used) / Double(total)
                let mode = ram ? settings?.memory ?? .used : settings?.storage ?? .available
                if mode == .percent { reservedDigits = 2 }
                text = mode == .percent ? PanelFormat.percent(fraction * 100)
                    : PanelFormat.capacity(mode == .available ? total - used : used, style: ram ? .memory : .file)
                if style == .graphValue { graphic = ram ? .memory(fraction) : .ring(fraction) }
            case .network, .disk:
                let net = snapshot.network
                let disk = snapshot.diskActivity
                var rates: [Part] = []
                func rate(_ value: Double, _ valid: Bool) -> String {
                    guard valid else { return "—" }
                    if style == .stacked && value < 1000 { return "\(Int(value)) B/s" }
                    return PanelFormat.rate(value)
                }
                if style != .outgoing {
                    rates.append(metric == .network
                        ? Part(graphic: .transfer(.download), text: rate(net.downloadBytesPerSecond, net.isAvailable),
                               networkRate: net.isAvailable ? net.downloadBytesPerSecond : nil)
                        : Part(graphic: .transfer(.read), text: rate(disk.readBytesPerSecond, disk.hasReadRate)))
                }
                if style != .incoming {
                    rates.append(metric == .network
                        ? Part(graphic: .transfer(.upload), text: rate(net.uploadBytesPerSecond, net.isAvailable),
                               networkRate: net.isAvailable ? net.uploadBytesPerSecond : nil)
                        : Part(graphic: .transfer(.write), text: rate(disk.writeBytesPerSecond, disk.hasWriteRate)))
                }
                if style == .stacked { rates.reverse() } // 上行在上，读屏顺序与界面一致。
                return rates
            }
            return [Part(graphic: graphic, text: text, reservedDigits: reservedDigits)]
        }

        private static let graphPointCount = 18

        private static func history(_ metric: MenuBarValue, fanValue: MenuBarFanValue, monitor: SystemMonitor) -> [Double] {
            switch metric {
            case .fanSpeed: recentValues(monitor.thermalHistory) { fanValue.rpm($0.fanRPM) }
            case .power: Array(monitor.powerHistory.suffix(graphPointCount))
            case .temperature: recentValues(monitor.thermalHistory) { hotterChip($0.cpu, $0.gpu) }
            case .gpu: Array(monitor.gpuHistory.suffix(8))
            default: []
            }
        }

        /// 缺失读数不占图表点位，倒序取满再恢复时间顺序。
        static func recentValues(
            _ history: [SystemMonitor.ThermalSample], value: (SystemMonitor.ThermalSample) -> Double?
        ) -> [Double] {
            var result: [Double] = []
            result.reserveCapacity(graphPointCount)
            for sample in history.reversed() {
                if let reading = value(sample) { result.append(reading) }
                if result.count == graphPointCount { break }
            }
            result.reverse()
            return result
        }

        /// 温度取 CPU、GPU 较高者，和强冷曲线用的温度来源一致
        private static func hotterChip(_ cpu: Double?, _ gpu: Double?) -> Double? {
            if let cpu, let gpu { return max(cpu, gpu) }
            return cpu ?? gpu
        }
    }

    private let overlay: MenuBarMotionOverlayView?
    private var playback: AnyCancellable?
    private var items: [Item] = []
    private var layoutInfo = MenuBarLayout()
    var onSelect: ((MenuBarValue) -> Void)?

    init(items: [Item], playsFan: Bool = true) {
        overlay = playsFan || items.contains(where: { $0.metric == .network }) ? MenuBarMotionOverlayView() : nil
        super.init(frame: .zero)
        imageScaling = .scaleProportionallyDown
        contentTintColor = .labelColor
        if let overlay {
            addSubview(overlay)
            playback = MenuBarMotionPlayback.shared.$isPaused.dropFirst().sink { [weak self] paused in
                guard let self else { return }
                updateMotion(isPaused: paused)
            }
        }
        update(items: items)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard onSelect != nil, super.hitTest(point) != nil else { return nil }
        return self
    }

    override func resetCursorRects() {
        if onSelect != nil { addCursorRect(visibleRect, cursor: .pointingHand) }
    }

    override func mouseUp(with event: NSEvent) {
        let x = convert(event.locationInWindow, from: nil).x
        if let index = layoutInfo.ranges.firstIndex(where: { $0.contains(x) }) {
            onSelect?(items[index].metric)
        }
    }

    func update(items: [Item]) {
        guard self.items != items else { return }
        if !items.elementsEqual(self.items, by: { $0.hasSameImage(as: $1) }) {
            layoutInfo = MenuBarLayout(items)
            image = layoutInfo.image(includesFanIcon: overlay == nil)
            setFrameSize(layoutInfo.size)
            overlay?.frame = bounds
        }
        self.items = items
        setAccessibilityLabel(items.map(\.accessibilityLabel).joined(separator: ", "))
        updateMotion(isPaused: MenuBarMotionPlayback.shared.isPaused)
    }

    private func updateMotion(isPaused: Bool) {
        guard let overlay else { return }
        let motion = layoutInfo.placement(in: items)
        overlay.update(motion.fan, network: motion.network, isPaused: isPaused)
    }

    override func layout() {
        super.layout()
        guard let overlay, layoutInfo.size.width > 0 else { return }
        // 预览卡片放不下较长的速率时，动画和底图一起等比例缩小。
        let scale = min(1, bounds.width / layoutInfo.size.width)
        let size = NSSize(width: layoutInfo.size.width * scale, height: layoutInfo.size.height * scale)
        overlay.frame = NSRect(x: bounds.midX - size.width / 2, y: bounds.midY - size.height / 2,
                               width: size.width, height: size.height)
        overlay.bounds.size = layoutInfo.size
    }
}

private struct MenuBarLayout {
    typealias Graphic = MenuBarStrip.Graphic
    private struct Run {
        let graphic: Graphic?
        let rect: NSRect
        let string: NSAttributedString
        let origin: NSPoint
    }
    private var runs: [Run] = []
    private(set) var ranges: [Range<CGFloat>] = []
    private(set) var size = NSSize(width: 0, height: 16)
    private var fanIndex: Int?
    private var transfers: [(item: Int, part: Int, origin: CGFloat, direction: MenuBarStrip.Transfer)] = []
    var hasMotion: Bool { fanIndex != nil || !transfers.isEmpty }

    init(_ items: [MenuBarStrip.Item] = []) {
        if items.contains(where: \.stacked) { size.height = 22 }
        let inset = (size.height - 16) / 2
        let font = NSFont.fanitoDigits(ofSize: 12, weight: .semibold)
        let unitFont = NSFont.fanitoDigits(ofSize: 11, weight: .medium)
        for (index, item) in items.enumerated() {
            if index > 0 { size.width += 14 }
            let start = size.width
            if item.stacked {
                appendStacked(item, index: index)
                ranges.append(start..<size.width)
                continue
            }
            for (i, part) in item.parts.enumerated() {
                if i > 0 { size.width += 7 }
                let width: CGFloat
                switch part.graphic {
                case .fan: width = 16; fanIndex = index
                case .graph, .bars, .memory: width = 22
                case let .transfer(direction):
                    width = 16
                    if direction == .download || direction == .upload {
                        transfers.append((index, i, size.width, direction))
                    }
                case .symbol, .ring: width = 16
                case nil: width = 0
                }
                let rect = NSRect(x: size.width, y: inset, width: width, height: 16)
                size.width += width
                let string = Self.reading(part.text, font: font, unitFont: unitFont)
                let measured = string.size()
                if width > 0 && string.length > 0 { size.width += 4 }
                // 为速率留出常见位数，KB/s 与 MB/s 切换时不挤动相邻图标。
                let minimum: CGFloat = item.metric == .network || item.metric == .disk ? 58 : 0
                // 占用、温度、功耗和转速按常见位数留宽并右对齐，9% 和 10% 的宽度相同，单位不左右移。
                var reserved: CGFloat = 0
                if let digits = part.reservedDigits {
                    let template = Self.reading(Self.template(part.text, digits: digits), font: font, unitFont: unitFont)
                    reserved = ceil(template.size().width)
                }
                let textWidth = max(ceil(measured.width), minimum, reserved)
                let origin = NSPoint(x: size.width + reserved - min(reserved, ceil(measured.width)),
                                     y: floor((size.height - measured.height) / 2))
                size.width += textWidth
                runs.append(Run(graphic: part.graphic, rect: rect, string: string, origin: origin))
            }
            ranges.append(start..<size.width)
        }
    }

    /// 单位（最后一个空格起）用小一号字体。
    private static func reading(_ text: String, font: NSFont, unitFont: NSFont) -> NSAttributedString {
        let string = NSMutableAttributedString(string: text, attributes: [.font: font, .foregroundColor: NSColor.black])
        if let separator = text.lastIndex(of: " ") {
            string.addAttribute(.font, value: unitFont, range: NSRange(separator..., in: text))
        }
        return string
    }

    /// 把开头的数字换成 `digits` 个 0，用来给常见位数留宽。
    private static func template(_ text: String, digits: Int) -> String {
        let end = text.firstIndex { !$0.isNumber && $0 != "." } ?? text.endIndex
        let shown = text[..<end].filter(\.isNumber).count
        guard shown < digits else { return text }
        return String(repeating: "0", count: digits) + text[end...]
    }

    private mutating func appendStacked(_ item: MenuBarStrip.Item, index: Int) {
        let font = NSFont.fanitoDigits(ofSize: 10, weight: .semibold)
        let unitFont = NSFont.fanitoDigits(ofSize: 8.5, weight: .medium)
        let rows = item.parts.map { part in
            let split = part.text.lastIndex(where: \.isWhitespace) ?? part.text.endIndex
            let value = NSAttributedString(string: String(part.text[..<split]),
                                           attributes: [.font: font, .foregroundColor: NSColor.black])
            let unit = NSAttributedString(string: String(part.text[split...].dropFirst()),
                                          attributes: [.font: unitFont, .foregroundColor: NSColor.black.opacity(0.76)])
            return (value: value, unit: unit)
        }
        // 两行共用数字和单位列，预留常见位数，避免相邻指标左右跳动。
        let valueWidth = ceil(max(rows[0].value.size().width, rows[1].value.size().width))
        let unitWidth = ceil(max(rows[0].unit.size().width, rows[1].unit.size().width,
                                 ("MB/s" as NSString).size(withAttributes: [.font: unitFont]).width))
        let right = size.width + 13 + max(valueWidth, ceil(("00" as NSString).size(withAttributes: [.font: font]).width))
        for (i, row) in rows.enumerated() {
            guard case let .transfer(direction) = item.parts[i].graphic else { continue }
            transfers.append((index, i, size.width, direction))
            let center = i == 0 ? 16.5 : 5.5
            runs.append(Run(graphic: nil, rect: .zero, string: row.value,
                            origin: NSPoint(x: right - row.value.size().width, y: floor(center - row.value.size().height / 2))))
            runs.append(Run(graphic: nil, rect: .zero, string: row.unit,
                            origin: NSPoint(x: right + 3, y: floor(center - row.unit.size().height / 2 - 0.5))))
        }
        size.width += 16 + max(valueWidth, ceil(("00.0" as NSString).size(withAttributes: [.font: font]).width)) + unitWidth
    }

    struct Placement {
        var fan: MenuBarFanPlacement?
        var network: [MenuBarNetworkPulse.Placement] = []
    }

    func placement(in items: [MenuBarStrip.Item]) -> Placement {
        var placement = Placement()
        if let fanIndex, let speed = items[fanIndex].fanTurnsPerSecond {
            placement.fan = MenuBarFanPlacement(origin: ranges[fanIndex].lowerBound, turnsPerSecond: speed)
        }
        placement.network = transfers.map {
            MenuBarNetworkPulse.Placement(origin: $0.origin, direction: $0.direction,
                                          bytesPerSecond: items[$0.item].parts[$0.part].networkRate,
                                          stacked: items[$0.item].stacked)
        }
        return placement
    }

    func image(includesFanIcon: Bool) -> NSImage {
        let image = NSImage(size: size, flipped: false) { [runs] _ in
            for run in runs {
                let rect = run.rect
                switch run.graphic {
                case .fan:
                    if includesFanIcon { MenuBarIcon.fanImage(side: rect.width).draw(in: rect) }
                case .transfer(.download), .transfer(.upload):
                    break // 上下行由独立图层绘制。
                case let .transfer(direction):
                    NSImage(named: "Menu" + direction.rawValue)?.draw(in: rect)
                case let .symbol(symbol):
                    let config = NSImage.SymbolConfiguration(pointSize: 12, weight: .medium)
                    if let icon = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
                        .withSymbolConfiguration(config) {
                        let scale = min(rect.width / icon.size.width, rect.height / icon.size.height, 1)
                        let w = icon.size.width * scale, h = icon.size.height * scale
                        icon.draw(in: NSRect(x: rect.midX - w / 2, y: rect.midY - h / 2, width: w, height: h))
                    }
                case let .graph(points): Self.drawGraph(points, in: rect.insetBy(dx: 0, dy: 2))
                case let .ring(used):
                    let circle = NSBezierPath(ovalIn: rect.insetBy(dx: 2, dy: 2))
                    circle.lineWidth = 2.5
                    NSColor.black.withAlphaComponent(0.22).setStroke()
                    circle.stroke()
                    let arc = NSBezierPath()
                    arc.appendArc(withCenter: NSPoint(x: rect.midX, y: rect.midY), radius: 6,
                                  startAngle: 90, endAngle: 90 - 360 * used, clockwise: true)
                    arc.lineWidth = 2.5
                    NSColor.black.setStroke()
                    arc.stroke()
                case let .memory(used):
                    let track = rect.insetBy(dx: 0, dy: 4)
                    NSColor.black.withAlphaComponent(0.22).setFill()
                    NSBezierPath(roundedRect: track, xRadius: 3, yRadius: 3).fill()
                    NSColor.black.setFill()
                    NSBezierPath(roundedRect: NSRect(x: track.minX, y: track.minY, width: track.width * used,
                                                     height: track.height), xRadius: 3, yRadius: 3).fill()
                case let .bars(points):
                    let step = rect.width / CGFloat(max(1, points.count))
                    NSColor.black.setFill()
                    for (i, point) in points.enumerated() {
                        let bar = NSRect(x: rect.minX + CGFloat(i) * step, y: rect.minY + 2, width: step * 0.75,
                                         height: max(1, point * 0.12))
                        NSBezierPath(roundedRect: bar, xRadius: 0.6, yRadius: 0.6).fill()
                    }
                case nil: break
                }
                run.string.draw(at: run.origin)
            }
            return true
        }
        image.isTemplate = true
        return image
    }

    private static func drawGraph(_ values: [Double], in bounds: NSRect) {
        guard !values.isEmpty else { return }
        let minimum = values.min() ?? 0
        let maximum = values.max() ?? minimum
        let horizontalInset: CGFloat = 1
        let verticalInset: CGFloat = 1
        let drawingWidth = max(0, bounds.width - horizontalInset * 2)
        let drawingHeight = max(0, bounds.height - verticalInset * 2)
        let path = NSBezierPath()
        path.lineWidth = 1.2
        path.lineCapStyle = .round
        path.lineJoinStyle = .round

        for (index, value) in values.enumerated() {
            let fraction = maximum > minimum ? (value - minimum) / (maximum - minimum) : 0.5
            let x = bounds.minX + horizontalInset
                + drawingWidth * CGFloat(index) / CGFloat(max(1, values.count - 1))
            let y = bounds.minY + verticalInset + drawingHeight * CGFloat(fraction)
            let point = NSPoint(x: x, y: y)
            if index == 0 {
                path.move(to: point)
            } else {
                path.line(to: point)
            }
        }

        if values.count == 1 {
            path.line(to: NSPoint(x: bounds.maxX - horizontalInset, y: path.currentPoint.y))
        }
        NSColor.black.setStroke()
        path.stroke()
    }
}

private final class MenuBarStatusOverlays {
    private var views: [ObjectIdentifier: MenuBarMotionOverlayView] = [:]
    private var pendingUpdate: DispatchWorkItem?
    var needsAttachment: Bool { views.isEmpty }

    func update(button: NSStatusBarButton, placement: MenuBarLayout.Placement, isPaused: Bool) {
        pendingUpdate?.cancel()
        // 等按钮按新图片宽度完成布局再对齐图层。
        let work = DispatchWorkItem { [weak self, weak button] in
            guard let button else { return }
            self?.attach(button: button, placement: placement, isPaused: isPaused)
        }
        pendingUpdate = work
        DispatchQueue.main.async(execute: work)
    }

    func removeAll() {
        pendingUpdate?.cancel()
        pendingUpdate = nil
        views.values.forEach { $0.removeFromSuperview() }
        views.removeAll()
    }

    // 仅显示数值时也有副屏按钮，不能依赖动画图层判断点击区域。
    static func roots(for button: NSStatusBarButton) -> [NSView] {
        guard let primary = button.window else { return [] }
        return [button] + NSApp.windows.compactMap { window in
            guard window !== primary, type(of: window) == type(of: primary),
                  window.isVisible, window.screen != nil else { return nil }
            return window.contentView
        }
    }

    private func attach(button: NSStatusBarButton, placement: MenuBarLayout.Placement, isPaused: Bool) {
        guard let primary = button.window, let size = button.image?.size else { return }

        let roots = Self.roots(for: button)
        let active = Set(roots.map(ObjectIdentifier.init))
        for key in views.keys where !active.contains(key) {
            views.removeValue(forKey: key)?.removeFromSuperview()
        }

        for root in roots {
            let key = ObjectIdentifier(root)
            let overlay: MenuBarMotionOverlayView
            if let existing = views[key] {
                overlay = existing
            } else {
                overlay = MenuBarMotionOverlayView()
                overlay.autoresizingMask = [.minXMargin, .maxXMargin, .minYMargin, .maxYMargin]
                root.addSubview(overlay, positioned: .above, relativeTo: nil)
                views[key] = overlay
            }
            let scale = root.window?.backingScaleFactor ?? 1
            overlay.frame = CGRect(
                x: ((root.bounds.midX - size.width / 2) * scale).rounded() / scale,
                y: ((root.bounds.midY - size.height / 2) * scale).rounded() / scale,
                width: size.width,
                height: size.height
            )
            // 承载按钮的原窗口随菜单栏焦点移动，其余窗口显示系统复制出来的菜单栏。
            let surface: MenuBarFanSurface = root === button && primary.screen != nil
                ? .activeMenuBar : .inactiveMenuBar
            overlay.update(placement.fan, network: placement.network, isPaused: isPaused, surface: surface)
        }
    }
}
