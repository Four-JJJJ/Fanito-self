import AppKit
import QuartzCore

/// 叶片只画一次，变速时调整图层的本地时间，保持转角连续。
final class FanReadoutGraphic: NSView {
    private let rotor = CALayer()

    init() {
        super.init(frame: NSRect(x: 0, y: 0, width: 34, height: 34))
        wantsLayer = true
        setAccessibilityElement(false)
        let housing = CALayer()
        housing.frame = bounds
        housing.contents = NSImage(named: "FanHousing")?.cgImage(forProposedRect: nil, context: nil, hints: nil)
        layer?.addSublayer(housing)
        rotor.frame = bounds
        rotor.contents = NSImage(named: "FanRotor")?.cgImage(forProposedRect: nil, context: nil, hints: nil)
        rotor.speed = 0
        layer?.addSublayer(rotor)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func update(rpm: Double, active: Bool) {
        let speed = active && rpm > 0 && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
            ? Float(rpm / 2000) : 0
        guard speed != rotor.speed else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let now = CACurrentMediaTime()
        let phase = rotor.convertTime(now, from: nil).truncatingRemainder(dividingBy: 1)
        rotor.beginTime = now
        rotor.timeOffset = speed == 0 ? 0 : phase
        rotor.speed = speed
        if speed == 0 {
            rotor.removeAnimation(forKey: "spin")
        } else if rotor.animation(forKey: "spin") == nil {
            let spin = CABasicAnimation(keyPath: "transform.rotation.z")
            spin.fromValue = 0
            spin.toValue = 2 * Double.pi
            spin.beginTime = .leastNonzeroMagnitude
            spin.duration = 1
            spin.repeatCount = .infinity
            spin.isRemovedOnCompletion = false
            rotor.add(spin, forKey: "spin")
        }
        CATransaction.commit()
    }
}

/// 服务提示和菜单栏保留原来的四叶图标。
final class FanBladesGraphic: NSView {
    override var isFlipped: Bool { true }

    private let rotor = CALayer()
    private let ring = CAShapeLayer()
    private let hub = CAShapeLayer()

    init(size: CGFloat) {
        super.init(frame: NSRect(x: 0, y: 0, width: size, height: size))
        wantsLayer = true
        setAccessibilityElement(false)
        let scale = size / 100
        var transform = CGAffineTransform(scaleX: scale, y: scale)
        ring.path = CGPath(ellipseIn: CGRect(x: 3, y: 3, width: 94, height: 94), transform: &transform)
        ring.lineWidth = scale * 2
        hub.path = CGPath(ellipseIn: CGRect(x: 42, y: 42, width: 16, height: 16), transform: &transform)
        for part in [ring, rotor, hub] {
            part.frame = bounds
            layer?.addSublayer(part)
        }
        for blade in Self.blades {
            let shape = CAShapeLayer()
            shape.frame = bounds
            shape.path = blade.path.copy(using: &transform)
            shape.opacity = blade.opacity
            rotor.addSublayer(shape)
        }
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
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            let ink = FanitoPalette.foreground
            ring.fillColor = ink.opacity(0.06).cgColor
            ring.strokeColor = ink.opacity(0.16).cgColor
            hub.fillColor = ink.opacity(0.95).cgColor
            for case let blade as CAShapeLayer in rotor.sublayers ?? [] { blade.fillColor = ink.cgColor }
            CATransaction.commit()
        }
    }

    private nonisolated static let blades: [(path: CGPath, opacity: Float)] = {
        let petal = CGMutablePath()
        petal.move(to: CGPoint(x: 50, y: 47))
        petal.addCurve(to: CGPoint(x: 27, y: 22), control1: CGPoint(x: 44, y: 36), control2: CGPoint(x: 30, y: 32))
        petal.addCurve(to: CGPoint(x: 45, y: 8), control1: CGPoint(x: 24, y: 12), control2: CGPoint(x: 35, y: 6))
        petal.addCurve(to: CGPoint(x: 57, y: 36), control1: CGPoint(x: 56, y: 10), control2: CGPoint(x: 61, y: 22))
        petal.addCurve(to: CGPoint(x: 50, y: 47), control1: CGPoint(x: 56, y: 41), control2: CGPoint(x: 53, y: 45))
        petal.closeSubpath()
        let opacities: [Float] = [0.92, 0.62, 0.42, 0.26]
        return opacities.enumerated().map { index, opacity in
            var transform = CGAffineTransform(translationX: 50, y: 50)
                .rotated(by: CGFloat(index * 90 - 20) * .pi / 180)
                .translatedBy(x: -50, y: -50)
            return (petal.copy(using: &transform)!, opacity)
        }
    }()

    /// 菜单栏用同一组叶片，四片都画实心，轴心外挖一圈细缝。
    nonisolated static func drawTemplate(in context: CGContext, rect: CGRect) {
        let scale = min(rect.width, rect.height) / 100
        context.saveGState()
        context.translateBy(x: rect.midX - 50 * scale, y: rect.midY + 50 * scale)
        context.scaleBy(x: scale, y: -scale)
        context.setFillColor(gray: 0, alpha: 1)
        for blade in blades {
            context.addPath(blade.path)
            context.fillPath()
        }
        context.setBlendMode(.clear)
        context.fillEllipse(in: CGRect(x: 41, y: 41, width: 18, height: 18))
        context.setBlendMode(.normal)
        context.fillEllipse(in: CGRect(x: 44.5, y: 44.5, width: 11, height: 11))
        context.restoreGState()
    }
}
