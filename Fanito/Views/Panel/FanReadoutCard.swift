import AppKit
import QuartzCore
import SwiftUI

/// 右列只镜像图标和读数，进度条、最低和最高转速的位置保持不变。
final class FanReadoutCard: NSView {
    override var isFlipped: Bool { true }
    static let height: CGFloat = 87
    static let barY: CGFloat = 62
    let blades = FanReadoutGraphic()
    let slider = FanSlider(frame: .zero)
    private var showsManualControls = false
    private let percent = fanText(12, .semibold, color: FanitoPalette.foreground, digits: true)
    private let name = fanText(12)
    private let speed = NumericLabel(font: .fanitoDigits(ofSize: 24, weight: .semibold))
    private let unit = fanText(11, .medium, color: FanitoPalette.foregroundTertiary)
    private let captions = (0..<3).map { _ in fanText(10, color: FanitoPalette.foregroundTertiary, digits: true) }
    private let track = CALayer()
    private let fill = CALayer()
    private let marker = CALayer()

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        addSubview(blades)
        addSubview(speed)
        for field in [name, unit] + captions { addSubview(field) }
        unit.stringValue = "rpm"
        unit.sizeToFit()
        track.cornerRadius = 3
        track.masksToBounds = true
        fill.anchorPoint = .zero
        marker.cornerRadius = 1
        layer?.addSublayer(track)
        track.addSublayer(fill)
        layer?.addSublayer(marker)
        addSubview(percent)
        addSubview(slider)
        updateColors()
        setAccessibilityElement(true)
        setAccessibilityRole(.staticText)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateColors()
    }

    private func updateColors() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            track.backgroundColor = FanitoPalette.track.cgColor
            fill.backgroundColor = FanitoPalette.foreground.opacity(0.7).cgColor
            marker.backgroundColor = FanitoPalette.foreground.cgColor
            CATransaction.commit()
        }
    }

    func update(fan: FanUsage, count: Int, target: Double?, mirrored: Bool, active: Bool,
                manualPercent: Double? = nil, animateModeChange: Bool = false, pending: Bool = false) {
        let width = bounds.width
        let rpm = fan.revolutionsPerMinute
        let manual = manualPercent != nil
        if !manual || slider.tag != fan.index { slider.cancelDrag() }
        slider.tag = fan.index
        setAccessibilityRole(manual ? .group : .staticText)
        blades.setFrameOrigin(NSPoint(x: mirrored ? width - 34 : 0, y: 5))
        blades.update(rpm: rpm, active: active)
        name.alignment = mirrored ? .right : .left
        name.stringValue = FanLabel.title(for: fan, count: count)
        name.frame = NSRect(x: mirrored ? -2 : 42, y: 0, width: width - 40, height: 15)
        if manual {
            slider.frame = NSRect(x: 0, y: Self.barY - 12, width: width, height: 24)
            slider.setAccessibilityLabel(name.stringValue + " · " + FanitoLocalization.string("Manual fan speed"))
            let textWidth = ceil((name.stringValue as NSString).size(withAttributes: [.font: name.font!]).width)
            let labelWidth = min(textWidth + 6, width - 88)
            name.frame = NSRect(x: mirrored ? width - 42 - labelWidth : 42, y: 0, width: labelWidth, height: 15)
            percent.alignment = mirrored ? .right : .left
            percent.frame = NSRect(x: mirrored ? name.frame.minX - 46 : name.frame.maxX + 2, y: 0, width: 44, height: 15)
        }
        if showsManualControls != manual || !animateModeChange {
            showsManualControls = manual
            FanitoMotion.setManualControls([slider, percent], visible: manual, animated: animateModeChange)
        }
        speed.setNumericText(PanelFormat.rpm(rpm))
        let x = mirrored ? width - 44 - speed.frame.width - unit.frame.width + 3 : 42
        speed.setFrameOrigin(NSPoint(x: x, y: 15))
        unit.setFrameOrigin(NSPoint(x: speed.frame.maxX - 1, y: 15 + speed.firstBaselineOffsetFromTop - unit.firstBaselineOffsetFromTop))

        var fraction = 0.0
        if let low = fan.minimumRPM, let high = fan.maximumRPM, high > low {
            fraction = FanController.percent(forRPM: rpm, minimumRPM: low, maximumRPM: high) / 100
        }
        let filled = rpm <= 0 ? 0 : width * max(0.02, min(1, fraction))
        CATransaction.begin()
        CATransaction.setDisableActions(!active || track.frame.width != width || NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
        CATransaction.setAnimationTimingFunction(CAMediaTimingFunction(name: .easeOut))
        CATransaction.setAnimationDuration(0.24)
        track.frame = CGRect(x: 0, y: Self.barY - 3, width: width, height: 6)
        fill.frame = CGRect(x: 0, y: 0, width: filled, height: 6)
        marker.isHidden = !manual && filled == 0
        if !manual { positionMarker(at: filled) }
        CATransaction.commit()

        captions[0].stringValue = fan.minimumRPM.map { FanitoLocalization.format("Min %@", PanelFormat.rpm($0)) } ?? ""
        captions[2].stringValue = fan.maximumRPM.map { FanitoLocalization.format("Max %@", PanelFormat.rpm($0)) } ?? ""
        if let manualPercent {
            preview(manualPercent, for: fan, confirmed: pending ? nil : target)
            return
        }
        updateCaptions(target: target, stopped: rpm <= 0)
    }

    private func positionMarker(at x: CGFloat) {
        marker.frame = CGRect(x: min(max(x - 1, 0), bounds.width - 2), y: Self.barY - 6, width: 2, height: 12)
    }

    func preview(_ value: Double, for fan: FanUsage, confirmed: Double? = nil) {
        slider.doubleValue = value
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        positionMarker(at: bounds.width * value / 100)
        CATransaction.commit()
        percent.stringValue = PanelFormat.percent(value)
        slider.setAccessibilityValueDescription(percent.stringValue)
        var target = confirmed
        if confirmed == nil, let low = fan.minimumRPM, let high = fan.maximumRPM, high > low {
            target = FanController.rpm(forPercent: value, minimumRPM: low, maximumRPM: high)
        }
        updateCaptions(target: target, stopped: false)
    }

    private func updateCaptions(target: Double?, stopped: Bool) {
        let width = bounds.width
        if stopped {
            captions[1].stringValue = FanitoLocalization.string("Stopped")
        } else if let target, target > 0 {
            captions[1].stringValue = FanitoLocalization.format("Target %@", PanelFormat.rpm(target))
        } else {
            captions[1].stringValue = ""
        }
        for field in captions { field.sizeToFit() }
        let available = max(0, width + 4 - captions[0].frame.width - captions[2].frame.width)
        let centerWidth = min(available, captions[1].frame.width)
        captions[0].setFrameOrigin(NSPoint(x: -2, y: 74))
        captions[1].frame = NSRect(x: captions[0].frame.maxX + (available - centerWidth) / 2,
                                   y: 74, width: centerWidth, height: 13)
        captions[2].setFrameOrigin(NSPoint(x: width + 2 - captions[2].frame.width, y: 74))
        let values = [name.stringValue, showsManualControls ? percent.stringValue : "", speed.stringValue, unit.stringValue]
            + captions.map(\.stringValue)
        setAccessibilityLabel(values.filter { !$0.isEmpty }.joined(separator: " "))
    }
}
