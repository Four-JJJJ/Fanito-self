import AppKit
import SwiftUI

/// 面板最下面的 CPU 占用排行：标题行显示正在运行的应用数和整机 CPU 占用，份额条和前 3 名常驻，展开后列出前 5 个应用和其余合计。
/// 份额条和「其余」都来自同一次 ps 读数；整机占用取 CPU 区块的读数，多出的 kernel_task 等内核开销不进份额条。
final class ProcessSection: NSView {
    override var isFlipped: Bool { true }
    static let visibleCount = 5
    static let rowHeight: CGFloat = 30
    static let collapsedHeight: CGFloat = 70
    static let expandedHeight: CGFloat = listTop + CGFloat(visibleCount) * rowHeight + ProcessRestRow.height + 6
    /// 前 5 名在份额条里的深浅，其余用最浅的一档
    static let shades: [Double] = [1, 0.7, 0.5, 0.34, 0.22]
    static let restShade = 0.14
    private static let barTop: CGFloat = 32
    private static let legendTop: CGFloat = 48
    private static let listTop: CGFloat = 50

    private let monitor: SystemMonitor
    private let sampler = ProcessUsageSampler()
    private let header = ProcessHeaderButton()
    private let title = NSTextField(labelWithString: "")
    private let appsLabel = NSTextField(labelWithString: "")
    private let totalValue = NumericLabel(font: .fanitoDigits(ofSize: 12, weight: .semibold))
    private let chevron = NSImageView()
    private let track = CALayer()
    private let segments = (0...visibleCount).map { _ in CALayer() }
    /// 各段不悬停时的位置，和含后面那道缝的横向范围；悬停按指针 x 找段
    private var segmentFrames = [CGRect](repeating: .zero, count: visibleCount + 1)
    private var segmentSpans = [ClosedRange<CGFloat>?](repeating: nil, count: visibleCount + 1)
    private var hoveredSegment: Int?
    private let tip = ChartTooltipView(frame: .zero)
    private let legend = NSView()
    private let legendItems = (0..<3).map { _ in
        (swatch: CALayer(), name: NSTextField(labelWithString: ""), value: NSTextField(labelWithString: ""))
    }
    private let list = ProcessListView()
    private let rest = ProcessRestRow()
    private var rows: [String: ProcessRowView] = [:]
    private(set) var data: ProcessCPUSnapshot?
    /// 指针停在列表或份额条上时先存着新读数，移开再换，避免行换位后点到别的应用的「退出」，提示也不会跳成别的应用。
    private var pending: ProcessCPUSnapshot?
    private(set) var expanded: Bool
    private var active = false
    private var language: AppLanguage?
    private var dataRevision = 0
    private var renderedRevision = -1

    init(monitor: SystemMonitor) {
        self.monitor = monitor
        expanded = UserDefaults.standard.bool(forKey: PreferenceKey.processListExpanded)
        super.init(frame: NSRect(x: 0, y: 0, width: 368, height: Self.collapsedHeight))
        wantsLayer = true
        clipsToBounds = false

        // 标题行整行可点，悬停底色和系统块一样向两侧外扩 12pt。
        header.frame = NSRect(x: -12, y: -6, width: bounds.width + 24, height: 36)
        header.target = self
        header.action = #selector(toggle)
        title.font = .fanito(ofSize: 13, weight: .semibold)
        title.textColor = FanitoPalette.foreground
        appsLabel.font = .fanitoDigits(ofSize: 11)
        appsLabel.textColor = FanitoPalette.foregroundSecondary
        chevron.imageScaling = .scaleNone
        chevron.contentTintColor = FanitoPalette.foregroundTertiary
        chevron.frame = NSRect(x: header.bounds.width - 12 - 12, y: 12, width: 12, height: 12)
        [title, appsLabel, totalValue, chevron].forEach { header.addSubview($0) }
        addSubview(header)

        track.frame = CGRect(x: 0, y: Self.barTop, width: bounds.width, height: 8)
        track.cornerRadius = 3
        for segment in segments {
            segment.cornerRadius = 2
            track.addSublayer(segment)
        }
        layer?.addSublayer(track)

        legend.frame = NSRect(x: 0, y: Self.legendTop, width: bounds.width, height: 16)
        legend.wantsLayer = true
        for item in legendItems {
            item.swatch.cornerRadius = 2
            item.swatch.frame.size = CGSize(width: 7, height: 7)
            legend.layer?.addSublayer(item.swatch)
            item.name.font = .fanito(ofSize: 11)
            item.name.textColor = FanitoPalette.foregroundSecondary
            item.name.lineBreakMode = .byTruncatingTail
            item.value.font = .fanitoDigits(ofSize: 11, weight: .semibold)
            item.value.textColor = FanitoPalette.foreground
            legend.addSubview(item.name)
            legend.addSubview(item.value)
        }
        addSubview(legend)

        list.frame = NSRect(x: -12, y: Self.listTop, width: bounds.width + 24,
                            height: CGFloat(Self.visibleCount) * Self.rowHeight + ProcessRestRow.height)
        rest.frame = NSRect(x: 0, y: CGFloat(Self.visibleCount) * Self.rowHeight, width: list.bounds.width,
                            height: ProcessRestRow.height)
        list.addSubview(rest)
        addSubview(list)

        sampler.onUpdate = { [weak self] snapshot in
            guard let self, active else { return }
            // 还没有排行时没有「退出」目标要保护，第一次读数直接显示。
            if data != nil, pointerInList || hoveredSegment != nil {
                pending = snapshot
            } else {
                apply(snapshot)
            }
        }
        list.onExit = { [weak self] in
            guard let self, active, let pending else { return }
            apply(pending)
        }
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect],
                                       owner: self, userInfo: nil))
        updateColors()
        applyExpansion(animated: false)
    }

    required init?(coder: NSCoder) { nil }

    /// 面板打开时开始采样，关上就停并清掉旧数据，下次打开不显示过期的排名。
    func refresh(active: Bool) {
        guard active else {
            guard self.active else { return }
            self.active = false
            sampler.stop()
            data = nil
            pending = nil
            dataRevision += 1
            rows.values.forEach { $0.removeFromSuperview() }
            rows.removeAll()
            ProcessRowView.clearIconCache()
            hoveredSegment = nil
            tip.removeFromSuperview()
            return
        }
        if !self.active {
            self.active = true
            sampler.start()
        }
        render(animated: window?.isVisible == true)
    }

    private func apply(_ snapshot: ProcessCPUSnapshot) {
        pending = nil
        data = snapshot
        dataRevision += 1
        render(animated: true)
    }

    private var pointerInList: Bool {
        guard let window, window.isVisible, !list.isHidden else { return false }
        return list.bounds.contains(list.convert(window.mouseLocationOutsideOfEventStream, from: nil))
    }

    /// 前 5 名之外的占用和进程数，和前 5 名取自同一次读数
    static func ranking(_ snapshot: ProcessCPUSnapshot?) -> (top: [AppCPUUsage], restPercent: Double, restCount: Int) {
        let groups = snapshot?.groups ?? []
        let rest = groups.dropFirst(visibleCount)
        return (Array(groups.prefix(visibleCount)), rest.reduce(0) { $0 + $1.percent }, rest.reduce(0) { $0 + $1.processCount })
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateColors()
    }

    private func updateColors() {
        styleSegments(animated: false)
        effectiveAppearance.performAsCurrentDrawingAppearance {
            track.backgroundColor = FanitoPalette.track.cgColor
            for (index, item) in legendItems.enumerated() {
                item.swatch.backgroundColor = FanitoPalette.foreground.opacity(Self.shades[index]).cgColor
            }
        }
    }

    static func shade(_ index: Int) -> Double { index < shades.count ? shades[index] : restShade }

    private func updateTitles() {
        title.stringValue = FanitoLocalization.string("Top CPU Apps")
        title.sizeToFit()
        title.setFrameOrigin(NSPoint(x: 10, y: 18 - title.frame.height / 2))
        header.toolTip = FanitoLocalization.string("Apps using the most CPU right now, as shares of the whole CPU.")
        header.setAccessibilityLabel(title.stringValue)
    }

    private func render(animated: Bool) {
        let language = FanitoLocalization.currentLanguage
        if self.language != language {
            self.language = language
            updateTitles()
            renderedRevision = -1
        }
        if let count = data?.appCount {
            let apps = FanitoLocalization.format("%d apps", count)
            if appsLabel.stringValue != apps {
                appsLabel.stringValue = apps
                appsLabel.sizeToFit()
            }
        }
        totalValue.setNumericText(PanelFormat.percent(monitor.snapshot.cpu.total))
        totalValue.setFrameOrigin(NSPoint(x: chevron.frame.minX - 4 - totalValue.frame.width + 2,
                                          y: 18 - totalValue.frame.height / 2))
        appsLabel.setFrameOrigin(NSPoint(x: totalValue.frame.minX - 2 - appsLabel.frame.width,
                                         y: 18.5 - appsLabel.frame.height / 2))

        // 排行每 2 秒才变一次，面板刷新更快，没变就只更新标题行。
        guard renderedRevision != dataRevision else { return }
        renderedRevision = dataRevision
        let (top, restShare, restCount) = Self.ranking(data)
        let motion = animated && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        updateBar(top: top, rest: restShare, animated: motion)
        updateLegend(top)
        updateRows(top, animated: motion)
        rest.update(count: restCount, percent: restShare, visible: data != nil)
    }

    private func updateBar(top: [AppCPUUsage], rest: Double, animated: Bool) {
        let width = track.bounds.width
        var x: CGFloat = 0
        for index in segments.indices {
            let share = index < top.count ? top[index].percent : index == Self.visibleCount ? rest : 0
            let span = max(0, min(width - x, width * CGFloat(share) / 100))
            // 每段后面留 2pt 缝，太窄的段直接不画。
            segmentFrames[index] = CGRect(x: x, y: 0, width: max(0, span - 2), height: track.bounds.height)
            segmentSpans[index] = span > 2 ? x...(x + span) : nil
            x += span
        }
        styleSegments(animated: animated, duration: 0.45)
    }

    /// 悬停的段上下各长 2pt、提亮一档，其余压暗；不悬停时按份额条原样画
    private func styleSegments(animated: Bool, duration: CFTimeInterval = 0.2) {
        CATransaction.begin()
        CATransaction.setDisableActions(!animated)
        CATransaction.setAnimationDuration(duration)
        CATransaction.setAnimationTimingFunction(.init(name: .easeOut))
        effectiveAppearance.performAsCurrentDrawingAppearance {
            for (index, segment) in segments.enumerated() {
                let focused = hoveredSegment == index
                let shade = Self.shade(index)
                segment.frame = focused ? segmentFrames[index].insetBy(dx: 0, dy: -2) : segmentFrames[index]
                segment.opacity = hoveredSegment == nil || focused ? 1 : 0.4
                segment.backgroundColor = FanitoPalette.foreground.opacity(focused ? min(1, shade + 0.2) : shade).cgColor
            }
        }
        CATransaction.commit()
    }

    static func segmentIndex(at x: CGFloat, spans: [ClosedRange<CGFloat>?]) -> Int? {
        spans.firstIndex { $0?.contains(x) == true }
    }

    override func mouseEntered(with event: NSEvent) { mouseMoved(with: event) }

    override func mouseMoved(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        // 份额条只有 8pt 高，上下各放宽一些好指。
        let inBar = active && data != nil && point.y >= Self.barTop - 6 && point.y <= Self.barTop + 14
        setHoveredSegment(inBar ? Self.segmentIndex(at: point.x, spans: segmentSpans) : nil)
    }

    override func mouseExited(with event: NSEvent) { setHoveredSegment(nil) }

    private func setHoveredSegment(_ index: Int?) {
        guard hoveredSegment != index else { return }
        let appearing = hoveredSegment == nil
        hoveredSegment = index
        let motion = !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        styleSegments(animated: motion)
        if let index, let tooltip = tooltip(forSegment: index) {
            tip.show(tooltip, in: self, at: CGPoint(x: segmentFrames[index].midX, y: Self.barTop - 2), width: bounds.width)
            guard appearing else { return }
            tip.alphaValue = motion ? 0 : 1
            NSAnimationContext.animate(FanitoMotion.press) { tip.alphaValue = 1 }
        } else {
            if motion {
                NSAnimationContext.animate(FanitoMotion.press) { tip.alphaValue = 0 } completion: { [weak self] in
                    guard let self, hoveredSegment == nil else { return }
                    tip.removeFromSuperview()
                }
            } else {
                tip.removeFromSuperview()
            }
            if active, let pending { apply(pending) }
        }
    }

    private func tooltip(forSegment index: Int) -> ChartTooltip? {
        let (top, restShare, restCount) = Self.ranking(data)
        if index < top.count {
            let group = top[index]
            let note = group.note.map { FanitoLocalization.string($0) } ?? group.detailText
            return ChartTooltip(rows: [.init(name: group.displayName, value: ProcessRowView.percentText(group.percent),
                                             isEmphasized: true)],
                                note: note.isEmpty ? nil : note)
        }
        guard index == Self.visibleCount else { return nil }
        return ChartTooltip(rows: [.init(name: FanitoLocalization.format("Other %d processes", restCount),
                                         value: ProcessRowView.percentText(restShare), isEmphasized: true)])
    }

    private func updateLegend(_ top: [AppCPUUsage]) {
        let shown = Array(zip(legendItems, top))
        for (index, item) in legendItems.enumerated() where index >= shown.count {
            item.name.isHidden = true
            item.value.isHidden = true
            item.swatch.isHidden = true
        }
        var names: [CGFloat] = []
        var fixed = CGFloat(max(0, shown.count - 1)) * 12
        for (item, group) in shown {
            item.name.stringValue = group.displayName
            item.value.stringValue = ProcessRowView.percentText(group.percent)
            item.name.sizeToFit()
            item.value.sizeToFit()
            names.append(item.name.frame.width - 4)
            fixed += 7 + 5 + 4 + item.value.frame.width - 4
        }
        let cap = Self.nameCap(names, budget: legend.bounds.width - fixed)
        var x: CGFloat = 0
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for ((item, _), natural) in zip(shown, names) {
            item.swatch.isHidden = false
            item.name.isHidden = false
            item.value.isHidden = false
            item.swatch.frame.origin = CGPoint(x: x, y: 8 - 3.5)
            item.name.frame = NSRect(x: x + 12 - 2, y: 8 - item.name.frame.height / 2,
                                     width: min(natural, cap) + 4, height: item.name.frame.height)
            item.value.setFrameOrigin(NSPoint(x: item.name.frame.maxX - 2 + 4 - 2, y: 8 - item.value.frame.height / 2))
            x = item.value.frame.maxX - 2 + 12
        }
        CATransaction.commit()
    }

    /// 名字总宽超出预算时求一个统一上限：短名字保持原样，只截断长的，保证前 3 名都在。
    static func nameCap(_ widths: [CGFloat], budget: CGFloat) -> CGFloat {
        guard widths.reduce(0, +) > budget else { return .greatestFiniteMagnitude }
        var remaining = max(0, budget)
        let sorted = widths.sorted()
        for (index, width) in sorted.enumerated() {
            let share = remaining / CGFloat(sorted.count - index)
            if width > share { return share }
            remaining -= width
        }
        return remaining
    }

    private func updateRows(_ top: [AppCPUUsage], animated: Bool) {
        let running = data?.runningAppPaths ?? []
        let own = Bundle.main.bundleURL.standardizedFileURL.path
        var seen: Set<String> = []
        for (index, group) in top.enumerated() {
            seen.insert(group.id)
            let target = NSRect(x: 0, y: CGFloat(index) * Self.rowHeight, width: list.bounds.width, height: Self.rowHeight)
            let quittable = group.kind == .app && group.bundlePath.map { $0 != own && running.contains($0) } == true
            if let row = rows[group.id] {
                row.update(group, shade: Self.shades[index], quittable: quittable)
                guard row.frame != target else { continue }
                if animated {
                    NSAnimationContext.animate(FanitoMotion.standard) { row.frame = target }
                } else {
                    row.frame = target
                }
            } else {
                let row = ProcessRowView(frame: target)
                row.onQuit = { [weak self] in self?.quit(group) }
                row.update(group, shade: Self.shades[index], quittable: quittable)
                list.addSubview(row)
                rows[group.id] = row
                guard animated else { continue }
                row.alphaValue = 0
                NSAnimationContext.animate(FanitoMotion.standard) { row.alphaValue = 1 }
            }
        }
        for (id, row) in rows where !seen.contains(id) {
            row.removeFromSuperview()
            rows[id] = nil
        }
    }

    /// 正常退出：有未保存内容的应用会先询问，不是强制结束。
    private func quit(_ group: AppCPUUsage) {
        guard let path = group.bundlePath else { return }
        for app in NSWorkspace.shared.runningApplications
        where app.activationPolicy == .regular && app.bundleURL?.standardizedFileURL.path == path {
            app.terminate()
        }
    }

    @objc private func toggle() {
        expanded.toggle()
        UserDefaults.standard.set(expanded, forKey: PreferenceKey.processListExpanded)
        applyExpansion(animated: window?.isVisible == true)
    }

    private func applyExpansion(animated: Bool) {
        let expanded = expanded
        let height = expanded ? Self.expandedHeight : Self.collapsedHeight
        header.setAccessibilityExpanded(expanded)
        let symbol = NSImage(systemSymbolName: expanded ? "chevron.up" : "chevron.down", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 9, weight: .semibold)) ?? NSImage()
        guard animated, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else {
            chevron.image = symbol
            list.isHidden = !expanded
            FanitoMotion.applyDisclosure(list, shown: true)
            legend.isHidden = expanded
            legend.alphaValue = 1
            setFrameSize(NSSize(width: bounds.width, height: height))
            return
        }
        chevron.setSymbolImage(symbol, contentTransition: .replace.downUp)
        if expanded && list.isHidden {
            FanitoMotion.applyDisclosure(list, shown: false)
            list.isHidden = false
        }
        if !expanded && legend.isHidden {
            legend.alphaValue = 0
            legend.isHidden = false
        }
        NSAnimationContext.animate(FanitoMotion.disclosure) {
            frame.size.height = height
            FanitoMotion.applyDisclosure(list, shown: expanded)
            legend.alphaValue = expanded ? 0 : 1
        } completion: { [weak self] in
            // 动画中途又点了一次就以最新状态为准。
            guard let self, self.expanded == expanded else { return }
            list.isHidden = !expanded
            legend.isHidden = expanded
        }
    }
}

extension AppCPUUsage {
    var displayName: String { isLocalizedName ? FanitoLocalization.string(name) : name }

    /// 名字后面那行小字：系统进程写「系统」，多个进程写进程数
    var detailText: String {
        kind == .system ? FanitoLocalization.string("System")
            : processCount > 1 ? FanitoLocalization.format("%d processes", processCount) : ""
    }
}

private final class ProcessListView: NSView {
    override var isFlipped: Bool { true }
    var onExit: (() -> Void)?

    override init(frame: NSRect) {
        super.init(frame: frame)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .inVisibleRect, .activeAlways],
                                       owner: self, userInfo: nil))
    }

    required init?(coder: NSCoder) { nil }

    override func mouseExited(with event: NSEvent) { onExit?() }
}

/// 标题行：整行是一个按钮，标题、整机占用和箭头都放在里面，点哪都能展开收起。
private final class ProcessHeaderButton: FanitoButton {
    private let hover = CALayer()

    init() {
        super.init(frame: .zero)
        isBordered = false
        title = ""
        setButtonType(.momentaryChange)
        wantsLayer = true
        hover.cornerRadius = 12
        hover.cornerCurve = .continuous
        hover.opacity = 0
        layer?.addSublayer(hover)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .inVisibleRect, .activeAlways],
                                       owner: self, userInfo: nil))
    }

    required init?(coder: NSCoder) { nil }

    override func resetCursorRects() { addCursorRect(bounds, cursor: .pointingHand) }

    override func layout() {
        super.layout()
        hover.frame = bounds
        effectiveAppearance.performAsCurrentDrawingAppearance {
            hover.backgroundColor = FanitoPalette.foreground.opacity(isHighlighted ? 0.08 : 0.05).cgColor
        }
        CATransaction.begin()
        CATransaction.setDisableActions(NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
        CATransaction.setAnimationDuration(0.12)
        hover.opacity = hovered || isHighlighted ? 1 : 0
        CATransaction.commit()
    }
}

/// 一行：图标、名字、进程数或「系统」，右边是份额条里对应那段的色块和占比；悬停普通应用时色块换成「退出」。
final class ProcessRowView: NSView {
    override var isFlipped: Bool { true }
    private let hover = CALayer()
    private let icon = NSImageView()
    private let name = NSTextField(labelWithString: "")
    private let detail = NSTextField(labelWithString: "")
    private let swatch = CALayer()
    private let value = NumericLabel(font: .fanitoDigits(ofSize: 12, weight: .semibold))
    private lazy var quitButton = PanelButton(title: FanitoLocalization.string("Quit"), size: 11, radius: 6) { [weak self] in
        self?.onQuit?()
    }
    var onQuit: (() -> Void)?
    private(set) var group: AppCPUUsage?
    private var shade = 1.0
    private var quittable = false
    private var symbolIcon = false
    private(set) var hovered = false
    private static var icons: [String: NSImage] = [:]
    private static let maxCachedIcons = 32
    static var cachedIconCount: Int { icons.count }
    static func clearIconCache() { icons.removeAll() }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        hover.cornerRadius = 8
        hover.cornerCurve = .continuous
        hover.opacity = 0
        layer?.addSublayer(hover)
        name.font = .fanito(ofSize: 12, weight: .medium)
        name.textColor = FanitoPalette.foreground
        name.lineBreakMode = .byTruncatingTail
        detail.font = .fanito(ofSize: 11)
        detail.textColor = FanitoPalette.foregroundTertiary
        icon.imageScaling = .scaleProportionallyUpOrDown
        swatch.cornerRadius = 2
        layer?.addSublayer(swatch)
        quitButton.isHidden = true
        [icon, name, detail, value, quitButton].forEach { addSubview($0) }
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .inVisibleRect, .activeAlways],
                                       owner: self, userInfo: nil))
        setAccessibilityElement(true)
        setAccessibilityRole(.row)
    }

    required init?(coder: NSCoder) { nil }

    /// 小于 1% 但不为 0 时写「<1%」，不显示成 0%。
    static func percentText(_ value: Double) -> String {
        value > 0 && value.rounded() < 1 ? "<1%" : PanelFormat.percent(value)
    }

    func update(_ group: AppCPUUsage, shade: Double, quittable: Bool) {
        let changed = self.group?.id != group.id || self.group?.displayName != group.displayName
        self.group = group
        self.shade = shade
        self.quittable = quittable
        if changed { updateIcon(group) }
        let cores = group.perCorePercent / 100
        value.setNumericText(Self.percentText(group.percent), fit: false)
        value.toolTip = FanitoLocalization.format("About %@ cores · %d%% in Activity Monitor",
                                                  String(format: "%.1f", cores), Int(group.perCorePercent.rounded()))
        // 已知的系统进程给白话说明，其他系统进程给出完整路径，方便搜索。
        toolTip = group.note.map { FanitoLocalization.string($0) } ?? (group.kind == .system ? group.id : nil)
        relocalize()
        updateColors()
        updateHoverState()
    }

    private func relocalize() {
        guard let group else { return }
        let detailText = group.detailText
        let quitTitle = FanitoLocalization.string("Quit")
        quitButton.toolTip = FanitoLocalization.format("Quit %@", group.displayName)
        setAccessibilityLabel("\(group.displayName) \(value.stringValue)")
        guard name.stringValue != group.displayName || detail.stringValue != detailText || quitButton.title != quitTitle else { return }
        name.stringValue = group.displayName
        detail.stringValue = detailText
        quitButton.title = quitTitle
        needsLayout = true
    }

    override func layout() {
        super.layout()
        hover.frame = bounds
        let right = bounds.width - 12
        let valueHeight = max(value.intrinsicContentSize.height, 16)
        value.frame = NSRect(x: right + 2 - 46, y: (bounds.height - valueHeight) / 2, width: 46, height: valueHeight)
        let swatchX = right - 34 - 8 - 7
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        swatch.frame = CGRect(x: swatchX, y: (bounds.height - 7) / 2, width: 7, height: 7)
        CATransaction.commit()
        let buttonWidth = ceil((quitButton.title as NSString).size(withAttributes: [.font: quitButton.font!]).width) + 16
        quitButton.frame = NSRect(x: swatchX + 7 - buttonWidth, y: (bounds.height - 20) / 2, width: buttonWidth, height: 20)

        // 名字放不下时先截断名字，再不够就藏起进程数。
        let limit = (quitButton.isHidden ? swatchX : quitButton.frame.minX) - 8
        name.sizeToFit()
        detail.sizeToFit()
        let nameX: CGFloat = 38
        var available = limit - nameX
        detail.isHidden = detail.stringValue.isEmpty || available - (detail.frame.width - 4) - 6 < 40
        if !detail.isHidden { available -= detail.frame.width - 4 + 6 }
        let nameWidth = min(name.frame.width, available + 4)
        name.frame = NSRect(x: nameX - 2, y: (bounds.height - name.frame.height) / 2, width: nameWidth, height: name.frame.height)
        detail.setFrameOrigin(NSPoint(x: name.frame.maxX - 2 + 6 - 2, y: (bounds.height - detail.frame.height) / 2 + 0.5))
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateColors()
    }

    private func updateColors() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            hover.backgroundColor = FanitoPalette.foreground.opacity(0.05).cgColor
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            swatch.backgroundColor = FanitoPalette.foreground.opacity(shade).cgColor
            CATransaction.commit()
            icon.layer?.backgroundColor = symbolIcon ? FanitoPalette.chipSelected.cgColor : nil
        }
    }

    /// 有 .app 就用它的图标；没有的系统进程和命令行工具用磨砂小方块配符号，不用系统那个黑色 exec 图标。
    private func updateIcon(_ group: AppCPUUsage) {
        let file = [group.bundlePath, group.iconPath].compactMap { $0 }.first { FileManager.default.fileExists(atPath: $0) }
        symbolIcon = file == nil
        let size: CGFloat = symbolIcon ? 16 : 18
        icon.wantsLayer = true
        icon.layer?.cornerRadius = symbolIcon ? 4.5 : 0
        icon.layer?.cornerCurve = .continuous
        icon.imageScaling = symbolIcon ? .scaleNone : .scaleProportionallyUpOrDown
        icon.contentTintColor = symbolIcon ? FanitoPalette.foregroundSecondary : nil
        icon.frame = NSRect(x: 12 + (18 - size) / 2, y: (bounds.height - size) / 2, width: size, height: size)
        if let file {
            let image: NSImage
            if let cached = Self.icons[file] {
                image = cached
            } else {
                if Self.icons.count >= Self.maxCachedIcons { Self.icons.removeAll() }
                let loaded = NSWorkspace.shared.icon(forFile: file)
                loaded.size = NSSize(width: size, height: size)
                Self.icons[file] = loaded
                image = loaded
            }
            icon.image = image
        } else {
            let symbol = group.symbol ?? (group.kind == .system ? "gearshape" : "terminal")
            icon.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: 9, weight: .medium))
        }
    }

    override func mouseEntered(with event: NSEvent) { setHovered(true) }
    override func mouseExited(with event: NSEvent) { setHovered(false) }

    func setHovered(_ hovered: Bool) {
        guard self.hovered != hovered else { return }
        self.hovered = hovered
        updateHoverState()
    }

    private func updateHoverState() {
        let showsQuit = hovered && quittable
        if quitButton.isHidden == showsQuit {
            quitButton.isHidden = !showsQuit
            needsLayout = true
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        swatch.isHidden = showsQuit
        CATransaction.commit()
        CATransaction.begin()
        CATransaction.setDisableActions(NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
        CATransaction.setAnimationDuration(0.12)
        hover.opacity = hovered ? 1 : 0
        CATransaction.commit()
    }
}

/// 「其余 N 个进程」：色块放在图标那一列，对应份额条最浅的那段。
final class ProcessRestRow: NSView {
    static let height: CGFloat = 28
    override var isFlipped: Bool { true }
    private let swatch = CALayer()
    private let label = NSTextField(labelWithString: "")
    private let value = NSTextField(labelWithString: "")

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        swatch.cornerRadius = 2
        layer?.addSublayer(swatch)
        for field in [label, value] {
            field.font = .fanitoDigits(ofSize: 11)
            field.textColor = FanitoPalette.foregroundTertiary
            addSubview(field)
        }
        value.alignment = .right
        updateColors()
    }

    required init?(coder: NSCoder) { nil }

    func update(count: Int, percent: Double, visible: Bool) {
        isHidden = !visible
        guard visible else { return }
        label.stringValue = FanitoLocalization.format("Other %d processes", count)
        value.stringValue = ProcessRowView.percentText(percent)
        label.sizeToFit()
        value.sizeToFit()
        let right = bounds.width - 12
        label.setFrameOrigin(NSPoint(x: 38 - 2, y: (bounds.height - label.frame.height) / 2))
        value.setFrameOrigin(NSPoint(x: right + 2 - value.frame.width, y: (bounds.height - value.frame.height) / 2))
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        swatch.frame = CGRect(x: 12 + 5.5, y: (bounds.height - 7) / 2, width: 7, height: 7)
        CATransaction.commit()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateColors()
    }

    private func updateColors() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            swatch.backgroundColor = FanitoPalette.foreground.opacity(ProcessSection.restShade).cgColor
        }
    }
}
