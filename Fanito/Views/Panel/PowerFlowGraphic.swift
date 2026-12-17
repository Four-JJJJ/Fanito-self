import AppKit

/// 光点、箭头与电脑高亮使用同一条路径和 2.8 秒时钟；瓦数更新不重启动画。
final class PowerFlowGraphic: NSView {
    private let icons = (0..<3).map { _ in NSImageView() }
    private let labels = (0..<3).map { index in
        NumericLabel(font: .fanitoDigits(ofSize: index == 1 ? 11 : 10, weight: index == 1 ? .bold : .semibold))
    }
    private var wires: [CALayer] = []
    private var directions: [Int] = []
    private var running = false
    private let period = 2.8
    override var isFlipped: Bool { true }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        clipsToBounds = false
        for index in icons.indices {
            icons[index].wantsLayer = true
            addSubview(icons[index])
            addSubview(labels[index])
        }
    }

    required init?(coder: NSCoder) { fatalError() }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        directions = []
    }

    func update(power: PowerUsage, cursor: CGPoint?, active: Bool, tip: ChartTooltipView) {
        let hasBattery = power.batteryPercent != nil
        let plugged = power.isExternalPowerConnected
        let battery = power.batteryWatts ?? 0
        let charging = battery > 0.5
        let draining = battery < -0.5
        let count = hasBattery ? 3 : 2
        let hovered = cursor.map { min(count - 1, max(0, Int($0.x / bounds.width * CGFloat(count)))) }
        let xs = (hasBattery ? [0.1, 0.5, 0.9] : [0.1, 0.9]).map { $0 * bounds.width }
        let next = hasBattery ? [plugged ? 1 : 0, charging ? 1 : draining ? -1 : 0] : [plugged ? 1 : 0]
        let animated = active && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let redraw = directions != next || animated != running
        let values = [
            hasBattery ? (plugged ? Self.watts(power.adapterInputWatts) : "—") : "",
            Self.watts(power.systemLoadWatts), (charging ? "+" : "") + Self.watts(abs(battery))
        ]
        for i in 0..<count {
            let enabled = i == 0 ? plugged : charging || draining
            let color = enabled ? FanitoPalette.foregroundSecondary : FanitoPalette.foregroundQuaternary
            if redraw {
                let symbol = ["powerplug.fill", hasBattery ? "laptopcomputer" : "desktopcomputer", "battery.75percent"][i]
                let image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
                    .withSymbolConfiguration(.init(pointSize: i == 1 ? 11 : 10, weight: .medium))
                icons[i].image = image
                icons[i].contentTintColor = i == 1 ? FanitoPalette.foreground : color
                let size = image?.size ?? .zero
                icons[i].frame = NSRect(x: xs[i] - size.width / 2, y: 7 - size.height / 2, width: size.width, height: size.height)
            }
            let label = labels[i]
            let textColor = i == 2 && charging ? NSColor.systemGreen :
                i == 2 && plugged && draining ? FanitoPalette.red : i == 1 || hovered == i ? FanitoPalette.foreground : color
            label.setNumericText(values[i], color: textColor)
            label.setFrameOrigin(NSPoint(x: xs[i] - label.frame.width / 2, y: 19.5 - label.frame.height / 2))
        }
        labels[2].isHidden = !hasBattery
        icons[2].isHidden = !hasBattery
        if redraw {
            directions = next
            running = animated
            effectiveAppearance.performAsCurrentDrawingAppearance { redrawWires() }
        }
        if let hovered {
            let x = (CGFloat(hovered) + 0.5) / CGFloat(count) * bounds.width
            tip.show(powerTooltip(power, emphasized: hovered), in: self, at: CGPoint(x: x, y: 0), width: bounds.width)
        } else {
            tip.removeFromSuperview()
        }
    }

    private func redrawWires() {
        wires.forEach { $0.removeFromSuperlayer() }
        wires.removeAll()
        let main = icons[1].layer
        main?.removeAnimation(forKey: "arrival")
        main?.shadowColor = FanitoPalette.foreground.cgColor
        main?.shadowRadius = 3
        main?.shadowOffset = .zero
        let startTime = CACurrentMediaTime()
        var arrivals: [Int] = []
        for (index, direction) in directions.enumerated() {
            let left = icons[index].frame.maxX + 3.5
            let right = icons[index + 1].frame.minX - 3.5
            let start = CGPoint(x: direction < 0 ? right : left, y: 7)
            let end = CGPoint(x: direction < 0 ? left : right, y: 7)
            let dx = (end.x - start.x) * 0.35
            let dy: CGFloat = (index == 0) == (direction >= 0) ? -11 : 11
            let path = CGMutablePath()
            path.move(to: start)
            path.addCurve(to: end, control1: CGPoint(x: start.x + dx, y: start.y + dy),
                          control2: CGPoint(x: end.x - dx, y: end.y - dy))
            let line = CAShapeLayer()
            let charging = index == 1 && direction > 0
            let ink = FanitoPalette.foreground
            line.strokeColor = (charging ? NSColor.systemGreen : ink.opacity(direction == 0 ? 0.16 : 0.45)).cgColor
            line.fillColor = nil
            line.lineWidth = 1.5
            line.lineCap = .round
            line.lineJoin = .round
            line.path = path
            if direction == 0 {
                line.lineDashPattern = [3, 3]
            } else {
                let head = CGMutablePath()
                let transform = CGAffineTransform(translationX: end.x, y: end.y).rotated(by: atan2(dy, dx))
                head.move(to: CGPoint(x: -3, y: -3), transform: transform)
                head.addLine(to: CGPoint(x: 0.5, y: 0), transform: transform)
                head.addLine(to: CGPoint(x: -3, y: 3), transform: transform)
                head.addPath(path)
                line.path = head
            }
            layer?.addSublayer(line)
            wires.append(line)
            guard running && direction != 0 else { continue }
            let pulse = makePulse(charging ? .systemGreen : ink.opacity(0.95))
            line.addSublayer(pulse)
            let move = CAKeyframeAnimation(keyPath: "position")
            move.path = path
            move.rotationMode = .rotateAuto
            move.duration = period * 0.5
            move.fillMode = .forwards
            move.timingFunction = CAMediaTimingFunction(name: .easeIn)
            let fade = CAKeyframeAnimation(keyPath: "opacity")
            fade.keyTimes = [0, 0.08, 0.5, 0.58, 1]
            fade.values = [0, 1, 1, 0, 0]
            fade.duration = period
            let loop = CAAnimationGroup()
            loop.animations = [move, fade]
            loop.duration = period
            loop.beginTime = startTime + Double(index) * 0.35
            loop.repeatCount = .infinity
            pulse.add(loop, forKey: "current")
            if (index == 0 && direction > 0) || (index == 1 && direction < 0) { arrivals.append(index) }
        }
        guard !arrivals.isEmpty else { return }
        let glow = CAKeyframeAnimation(keyPath: "shadowOpacity")
        // 两股电流都流向电脑时，取两个脉冲亮度的较大值。
        let times = (0...100).map { Double($0) / 100 }
        glow.values = times.map { time -> Double in
            arrivals.map { index -> Double in
                let phase = time - Double(index) * 0.35 / period
                return max(0, min((phase - 0.48) / 0.08, (0.72 - phase) / 0.16)) * 0.9
            }.max() ?? 0
        }
        glow.beginTime = startTime
        glow.duration = period
        glow.repeatCount = .infinity
        main?.add(glow, forKey: "arrival")
    }

    private func makePulse(_ color: NSColor) -> CALayer {
        let strength = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? 0.85 : 0.22
        let halo = CAGradientLayer()
        halo.bounds = CGRect(x: 0, y: 0, width: 13, height: 6.5)
        halo.opacity = 0
        halo.type = .radial
        halo.startPoint = CGPoint(x: 0.5, y: 0.5)
        halo.endPoint = CGPoint(x: 1, y: 1)
        halo.locations = [0, 0.48, 1]
        halo.colors = [color.opacity(strength).cgColor, color.opacity(strength * 0.45).cgColor, color.opacity(0).cgColor]
        let core = CAShapeLayer()
        core.path = CGPath(ellipseIn: CGRect(x: 3.5, y: 2.15, width: 6, height: 2.2), transform: nil)
        core.fillColor = color.cgColor
        halo.addSublayer(core)
        return halo
    }

    private static func watts(_ value: Double?) -> String {
        value.map { String(format: "%.0f W", $0) } ?? "—"
    }

    /// 指到的功率项加亮，电池信息仅在内置电池可用时显示。
    func powerTooltip(_ power: PowerUsage, emphasized: Int) -> ChartTooltip {
        let draw = ChartTooltip.Row(name: FanitoLocalization.string("Power draw"), value: Self.watts(power.systemLoadWatts),
                                    isEmphasized: emphasized == 1)
        guard let percent = power.batteryPercent else {
            return ChartTooltip(rows: [draw])
        }
        let status = if power.isCharging {
            "Charging"
        } else if power.isExternalPowerConnected {
            percent >= 99 ? "Fully charged" : "Not charging"
        } else {
            "On battery"
        }
        var rows: [ChartTooltip.Row] = []
        if power.isExternalPowerConnected {
            rows.append(.init(name: FanitoLocalization.string("Power adapter"), value: Self.watts(power.adapterInputWatts),
                              isEmphasized: emphasized == 0))
        }
        rows.append(draw)
        if let battery = power.batteryWatts {
            rows.append(.init(name: FanitoLocalization.string("Battery"),
                              value: (battery > 0.5 ? "+" : battery < -0.5 ? "-" : "") + Self.watts(abs(battery)),
                              isEmphasized: emphasized == 2))
        }
        rows.append(.init(name: FanitoLocalization.string("Charge"), value: PanelFormat.percent(percent)))
        if !power.isExternalPowerConnected, let minutes = power.timeRemainingMinutes {
            rows.append(.init(name: FanitoLocalization.string("Time remaining"),
                              value: FanitoLocalization.format("%d h %d min", minutes / 60, minutes % 60)))
        }
        if let health = power.batteryHealthPercent {
            rows.append(.init(name: FanitoLocalization.string("Battery health"), value: PanelFormat.percent(health)))
        }
        if let cycles = power.cycleCount {
            rows.append(.init(name: FanitoLocalization.string("Cycle count"), value: String(cycles)))
        }
        return ChartTooltip(title: FanitoLocalization.string(status), rows: rows)
    }
}
