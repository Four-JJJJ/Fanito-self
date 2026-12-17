import AppKit
import SwiftUI

func fanText(_ size: CGFloat, _ weight: NSFont.Weight = .regular,
             color: NSColor = FanitoPalette.foregroundSecondary, digits: Bool = false) -> NSTextField {
    let field = NSTextField(labelWithString: "")
    field.font = digits ? .fanitoDigits(ofSize: size, weight: weight) : .fanito(ofSize: size, weight: weight)
    field.textColor = color
    field.lineBreakMode = .byTruncatingTail
    return field
}

final class FanControlSection: NSView {
    override var isFlipped: Bool { true }

    private let controller: FanController
    private var readouts: [FanReadoutCard] = []
    private let missing = fanText(12)
    private let picker = PanelSegments(style: .mode)
    private let summary = fanText(11)
    private let targets = fanText(11, digits: true)
    private let spinner = NSProgressIndicator()
    private let sync: PanelButton
    private var showsSync = false
    private var service: FanServiceCard?
    private var error: FanErrorCard?
    private let disclosures = NSHostingView(rootView: FanDisclosures(cards: [], animated: false))
    private var disclosureFrame = NSRect.zero
    private var wasActive = false
    private var countdownTimer: Timer?
    private var language = FanitoLocalization.currentLanguage

    init(fanController: FanController) {
        controller = fanController
        sync = PanelButton(circleDiameter: 22) { [weak fanController] in
            guard let fanController, fanController.mode == .manual else { return }
            fanController.setSyncManualFans(!fanController.syncManualFans)
        }
        super.init(frame: NSRect(x: 0, y: 0, width: 368, height: 0))
        sync.pressScale = 1
        sync.imagePosition = .imageOnly
        missing.alignment = .center
        summary.usesSingleLineMode = false
        summary.lineBreakMode = .byWordWrapping
        summary.maximumNumberOfLines = 2
        spinner.style = .spinning
        spinner.controlSize = .mini
        spinner.isDisplayedWhenStopped = false
        disclosures.sizingOptions = []
        clipsToBounds = true
        for child in [missing, picker, summary, targets, spinner, disclosures, sync] { addSubview(child) }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func refresh(active: Bool) {
        let fans = controller.fans
        // 缺读数时仍保留交还入口和错误原因。
        isHidden = fans.isEmpty && controller.phase == .released && controller.controlWarning == nil
        guard active && !isHidden else {
            stopCountdown()
            for row in readouts {
                row.blades.update(rpm: 0, active: false)
                row.slider.cancelDrag()
            }
            spinner.stopAnimation(nil)
            wasActive = false
            if isHidden { setFrameSize(NSSize(width: bounds.width, height: 0)) }
            return
        }
        let opening = !wasActive
        wasActive = true
        if opening { controller.refreshServiceStatus() }
        let width = bounds.width
        while readouts.count > fans.count { readouts.removeLast().removeFromSuperview() }
        while readouts.count < fans.count {
            let row = FanReadoutCard(frame: .zero)
            row.slider.target = self
            row.slider.action = #selector(adjustSpeed(_:))
            readouts.append(row)
            addSubview(row)
        }
        let manual = controller.mode == .manual
        let gap: CGFloat = manual ? 40 : 24
        let cellWidth = fans.count == 1 ? width : (width - gap) / 2
        let dragging = readouts.first { $0.slider.dragging }?.slider
        let showSync = manual && fans.count > 1
        let animate = !opening && window?.isVisible == true && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        if showSync {
            sync.frame = NSRect(x: bounds.midX - 13, y: FanReadoutCard.barY - 13, width: 26, height: 26)
            let linked = controller.syncManualFans
            let hint = FanitoLocalization.string(linked ? "Adjust fans independently" : "Link fans using the first fan’s percentage")
            if sync.toolTip != hint {
                sync.image = linked ? Self.linked : Self.unlinked
                sync.contentTintColor = linked ? FanitoPalette.foreground.opacity(0.88) : FanitoPalette.foregroundSecondary
                sync.needsLayout = true
                sync.toolTip = hint
                sync.setAccessibilityLabel(hint)
                sync.setAccessibilitySelected(linked)
            }
        }
        if opening || showsSync != showSync {
            showsSync = showSync
            FanitoMotion.setManualControls([sync], visible: showSync, animated: animate)
        }
        let height = FanReadoutCard.height
        let confirmed = controller.phase == .controlled && controller.activeMode == controller.mode
        let values = fans.map { fan -> Double? in
            if confirmed { return controller.confirmedTargets[fan.index].map(Double.init) }
            return controller.phase == .released ? fan.targetRPM : nil
        }
        for (offset, fan) in fans.enumerated() {
            let mirrored = offset % 2 == 1
            let row = readouts[offset]
            row.frame = NSRect(x: mirrored ? cellWidth + gap : 0, y: CGFloat(offset / 2) * (height + 16),
                               width: cellWidth, height: height)
            // 采样刷新时两侧继续显示正在拖动的目标，实测读数照常更新。
            var percent = manual ? controller.manualPercent(forFan: fan.index) : nil
            let previewing = dragging != nil && (controller.syncManualFans || dragging?.tag == fan.index)
            if manual, let dragging, previewing {
                percent = dragging.doubleValue
            }
            row.update(fan: fan, count: fans.count, target: values[offset], mirrored: mirrored,
                       active: active, manualPercent: percent, animateModeChange: animate,
                       pending: manual && (!confirmed || previewing))
        }
        missing.isHidden = !fans.isEmpty
        if fans.isEmpty {
            missing.stringValue = FanitoLocalization.string("Fan readings unavailable")
            missing.frame = NSRect(x: 0, y: 20, width: width, height: 16)
        }
        let bottom = readouts.last?.frame.maxY ?? 56
        let presets = controller.presets
        let modes = [.automatic] + presets.map { FanController.Mode.preset($0.id) } + [.manual]
        picker.onSelect = { [weak controller] index in
            switch modes[index] {
            case .automatic: controller?.selectAutomatic()
            case let .preset(id): controller?.selectPreset(id)
            case .manual: controller?.selectManual()
            }
        }
        picker.frame = NSRect(x: 0, y: bottom + 12, width: width, height: 28)
        picker.setAccessibilityLabel(FanitoLocalization.string("Fan mode"))
        picker.update(titles: [FanitoLocalization.string("Auto")] + presets.map(\.modeTitle) + [FanitoLocalization.string("Manual")],
                      selected: modes.firstIndex(of: controller.mode) ?? -1, opening: opening)
        let top = updateInfo(at: picker.frame.maxY, values: values)
        let relocalize = language != FanitoLocalization.currentLanguage
        language = FanitoLocalization.currentLanguage
        if relocalize || service?.state != controller.serviceState {
            service = nil
            switch controller.serviceState {
            case .notInstalled, .requiresApproval, .unavailable, .needsApplicationsFolder:
                service = FanServiceCard(controller: controller)
            case .ready, .checking: break
            }
        }
        let persistent = controller.phase == .recoveryRequired || controller.phase == .unknown
        if relocalize || error?.message != controller.controlWarning || (error?.persistent ?? false) != persistent {
            error = nil
            if let message = controller.controlWarning {
                error = FanErrorCard(message: message, persistent: persistent) { [weak controller] in
                    guard let controller, controller.lastError == message,
                          controller.phase != .recoveryRequired, controller.phase != .unknown else { return }
                    controller.dismissError()
                }
            }
        }
        let cards: [NSView] = [service, error].compactMap { $0 }
        let cardsHeight = cards.reduce(CGFloat.zero) { $0 + 10 + $1.frame.height }
        let target = NSRect(x: 0, y: top, width: width, height: cardsHeight)
        // 比较目标而非动画中的当前高度，避免采样刷新重启动画。
        guard opening || target != disclosureFrame || cards != disclosures.rootView.cards else { return }
        disclosureFrame = target
        disclosures.rootView = FanDisclosures(cards: cards, animated: animate)
        if animate {
            // 容器保留退场所需的空间。只让外层高度回弹，避免空卡片区越过零高度。
            disclosures.frame.size.height = max(disclosures.frame.height, target.height)
            NSAnimationContext.animate(FanitoMotion.disclosure) {
                disclosures.frame.origin = target.origin
                frame.size.height = target.maxY
            } completion: { [weak self] in
                guard let self, disclosureFrame == target else { return }
                disclosures.frame = target
            }
        } else {
            disclosures.frame = target
            frame.size.height = target.maxY
        }
    }

    @objc private func adjustSpeed(_ slider: FanSlider) {
        let fans = controller.fans
        guard wasActive, controller.mode == .manual, !slider.isHidden,
              let index = readouts.firstIndex(where: { $0.slider === slider }),
              fans.indices.contains(index), fans[index].index == slider.tag else { return }
        let value = slider.doubleValue.rounded()
        let linked = controller.syncManualFans
        for (row, fan) in zip(readouts, fans) where linked || fan.index == slider.tag {
            row.preview(value, for: fan)
        }
        guard !slider.dragging else { return }
        if linked { controller.setManualPercent(value) }
        else { controller.setManualPercent(value, forFan: slider.tag) }
    }

    static func countdown(_ seconds: TimeInterval) -> String {
        let remaining = max(0, ceil(seconds))
        return Duration.seconds(remaining).formatted(
            .time(pattern: remaining >= 3600 ? .hourMinuteSecond : .minuteSecond)
                .locale(FanitoLocalization.currentLanguage.locale)
        )
    }

    private func stopCountdown() {
        countdownTimer?.invalidate()
        countdownTimer = nil
    }

    private func startCountdown() {
        guard countdownTimer == nil else { return }
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] timer in
            MainActor.assumeIsolated {
                guard let self, self.controller.phase == .controlled, self.controller.activeMode == .manual,
                      let remaining = self.controller.manualRemaining else {
                    timer.invalidate()
                    self?.countdownTimer = nil
                    return
                }
                self.targets.stringValue = Self.countdown(remaining)
            }
        }
        timer.tolerance = 0.1
        countdownTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    /// 区分用户选择的模式和硬件已确认的模式。交还、等待授权或写入失败时不误报。
    private func updateInfo(at top: CGFloat, values: [Double?]) -> CGFloat {
        let phase = controller.phase
        let applying = phase == .applying || phase == .releasing
        var text = ""
        var trailing = ""
        var highlight: String?
        let remaining = phase == .controlled && controller.mode == .manual && controller.activeMode == .manual
            ? controller.manualRemaining : nil
        if remaining == nil { stopCountdown() }
        switch (phase, controller.mode) {
        case (.released, .automatic):
            text = FanitoLocalization.string("macOS adjusts on its own; fans may stop when it is cool")
        case (.controlled, .preset(let id)) where controller.activeMode == .preset(id):
            if let curve = controller.curve(for: id), let celsius = controller.controlTemperature {
                let temperature = PanelFormat.degrees(celsius, unit: .current, showUnit: true)
                text = FanitoLocalization.format("Adjusting by %@ at %@", curve.sensor.title, temperature)
                highlight = temperature
            }
            let rpms = values.compactMap { $0.map(PanelFormat.rpm) }
            if !rpms.isEmpty && rpms.count == values.count {
                trailing = FanitoLocalization.format("Confirmed %@", rpms.joined(separator: " · "))
            }
        case (.controlled, .manual) where controller.activeMode == .manual:
            if let remaining {
                text = FanitoLocalization.string("Time until handback")
                trailing = Self.countdown(remaining)
                startCountdown()
            }
        case (.recoveryRequired, _), (.unknown, _), (.releasing, _): break
        case (_, .manual): text = FanitoLocalization.string("Target, not applied yet")
        case (_, .preset): text = FanitoLocalization.string("Not applied yet")
        default: break
        }
        if applying {
            trailing = FanitoLocalization.string(phase == .releasing ? "Handing back to macOS…" : "Applying…")
            spinner.startAnimation(nil)
        } else {
            spinner.stopAnimation(nil)
        }
        summary.isHidden = text.isEmpty
        targets.isHidden = trailing.isEmpty
        guard !text.isEmpty || !trailing.isEmpty else { return top }
        targets.stringValue = trailing
        targets.sizeToFit()
        let rightWidth = trailing.isEmpty ? 0 : min(bounds.width - 30, max(remaining == nil ? 0 : 64, targets.frame.width))
        targets.alignment = .right
        targets.frame = NSRect(x: bounds.width - 2 - rightWidth, y: top + 8, width: rightWidth, height: 14)
        spinner.frame = NSRect(x: targets.frame.minX - 15, y: top + 9, width: 12, height: 12)
        let line = NSMutableAttributedString(string: text, attributes: [
            .font: NSFont.fanito(ofSize: 11), .foregroundColor: FanitoPalette.foregroundSecondary
        ])
        if let highlight {
            let range = (text as NSString).range(of: highlight, options: .backwards)
            if range.location != NSNotFound {
                line.addAttributes([.font: NSFont.fanito(ofSize: 11, weight: .semibold),
                                    .foregroundColor: FanitoPalette.foreground], range: range)
            }
        }
        summary.attributedStringValue = line
        let width = bounds.width - 4 - rightWidth - (applying ? 17 : 0) - (trailing.isEmpty ? 0 : 8)
        let measured = summary.cell?.cellSize(forBounds: NSRect(x: 0, y: 0, width: width, height: 32)).height ?? 14
        let height = min(28, max(14, ceil(measured)))
        summary.frame = NSRect(x: 2, y: top + 8, width: width, height: height)
        return summary.frame.maxY
    }
}

/// 管理服务和错误提示的插入、移除和重排。
private struct FanDisclosures: View {
    let cards: [NSView]
    let animated: Bool

    var body: some View {
        VStack(spacing: 0) {
            ForEach(cards, id: \.self) { card in
                Card(view: card)
                    .frame(width: card.frame.width, height: card.frame.height)
                    .padding(.top, 10)
                    .transition(.opacity.combined(with: .scale(scale: 0.985, anchor: .top)))
            }
        }
        .fixedSize()
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .animation(animated ? FanitoMotion.disclosure : nil, value: cards)
    }

    private struct Card: NSViewRepresentable {
        let view: NSView
        func makeNSView(context: Context) -> NSView { view }
        func updateNSView(_ nsView: NSView, context: Context) {}
    }
}

/// 风扇模式共用一个底槽，温度时间范围各段独立。长预设统一缩小字号后仍放不下就横向滚动。
final class PanelSegments: NSView {
    enum Style { case mode, range }
    let style: Style
    var onSelect: ((Int) -> Void)?
    private let scrollView = NSScrollView()
    private let row = NSView()
    private let highlight = NSView()
    private var buttons: [PanelButton] = []
    private var titles: [String] = []
    private var selected = -1
    private var available: CGFloat = 0

    init(style: Style) {
        self.style = style
        super.init(frame: .zero)
        wantsLayer = true
        if style != .range {
            scrollView.drawsBackground = false
            scrollView.documentView = row
            addSubview(scrollView)
        } else {
            addSubview(row)
        }
        row.wantsLayer = true
        highlight.wantsLayer = true
        highlight.layer?.cornerRadius = 6
        highlight.layer?.cornerCurve = .continuous
        highlight.layer?.borderWidth = 0.5
        highlight.layer?.shadowColor = NSColor.black.cgColor
        highlight.layer?.shadowOpacity = 0.08
        highlight.layer?.shadowOffset = CGSize(width: 0, height: -1)
        highlight.layer?.shadowRadius = 2
        row.addSubview(highlight)
        updateColors()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateColors()
    }

    private func updateColors() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            highlight.layer?.backgroundColor = FanitoPalette.chipSelected.cgColor
            highlight.layer?.borderColor = FanitoPalette.chipSelectedBorder.cgColor
        }
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        FanitoPalette.chip.setFill()
        if style != .range {
            let radius: CGFloat = 9
            NSBezierPath(roundedRect: bounds, xRadius: radius, yRadius: radius).fill()
            let border = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.25, dy: 0.25), xRadius: radius, yRadius: radius)
            border.lineWidth = 0.5
            FanitoPalette.panelLine.setStroke()
            border.stroke()
        } else {
            for button in buttons { NSBezierPath(roundedRect: button.frame, xRadius: 6, yRadius: 6).fill() }
        }
    }

    func update(titles: [String], selected: Int, opening: Bool = false) {
        let grouped = style != .range
        let inset: CGFloat = 3
        let width = grouped ? bounds.width - 2 * inset : 0
        let height: CGFloat = grouped ? bounds.height - 2 * inset : 22
        let rebuild = titles != self.titles || available != width
        guard rebuild || selected != self.selected || opening else { return }
        let animate = !rebuild && !opening && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let gap: CGFloat = grouped ? 2 : 4
        let spacing = gap * CGFloat(max(0, titles.count - 1))
        func widths(_ size: CGFloat, padding: CGFloat) -> [CGFloat] {
            let font = NSFont.fanito(ofSize: size, weight: .semibold)
            return titles.map { ceil(($0 as NSString).size(withAttributes: [.font: font]).width) + padding * 2 }
        }
        var size: CGFloat = grouped ? 11.5 : 11
        var lengths = widths(size, padding: 8)
        if grouped && lengths.reduce(0, +) + spacing > width {
            size = 10.5
            lengths = widths(size, padding: 5)
        }
        let total = lengths.reduce(0, +) + spacing
        let extra = max(0, width - total) / CGFloat(max(1, titles.count))
        row.frame = NSRect(x: 0, y: 0, width: max(total, width), height: height)
        if grouped { scrollView.frame = bounds.insetBy(dx: inset, dy: inset) }
        else { setFrameSize(row.frame.size) }
        if rebuild {
            buttons.forEach { $0.removeFromSuperview() }
            buttons = titles.enumerated().map { index, title in
                let button = PanelButton(title: title, size: size, radius: 6) { [weak self] in self?.onSelect?(index) }
                button.plain = true
                button.pressScale = 0.96
                row.addSubview(button)
                return button
            }
            needsDisplay = true
        }
        var x: CGFloat = 0
        for (index, button) in buttons.enumerated() {
            let isSelected = selected == index
            button.frame = NSRect(x: x, y: 0, width: lengths[index] + extra, height: height)
            button.selected = isSelected
            button.setAccessibilitySelected(isSelected)
            button.contentTintColor = isSelected ? FanitoPalette.foreground : FanitoPalette.foregroundSecondary
            button.font = .fanito(ofSize: size, weight: isSelected ? .semibold : grouped ? .medium : .regular)
            button.needsDisplay = true
            x = button.frame.maxX + gap
        }
        self.titles = titles
        self.selected = selected
        available = width
        highlight.isHidden = !buttons.indices.contains(selected)
        guard !highlight.isHidden else { return }
        let target = buttons[selected].frame
        let origin = NSPoint(x: min(max(0, target.midX - width / 2), max(0, total - width)), y: 0)
        if animate {
            NSAnimationContext.animate(FanitoMotion.standard) {
                highlight.frame = target
                if grouped { scrollView.contentView.animator().setBoundsOrigin(origin) }
            }
        } else {
            highlight.frame = target
            if grouped { scrollView.contentView.scroll(to: origin) }
        }
        if grouped { scrollView.reflectScrolledClipView(scrollView.contentView) }
    }
}
