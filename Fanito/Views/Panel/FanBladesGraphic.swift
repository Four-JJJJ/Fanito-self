import AppKit
import QuartzCore

/// 叶片只画一次，变速时调整图层的本地时间，保持转角连续。
final class FanReadoutGraphic: NSView {
    static let rotorImage = NSImage(named: "FanRotor")?.cgImage(forProposedRect: nil, context: nil, hints: nil)
    private let rotor = CALayer()

    init(size: CGFloat = 34) {
        super.init(frame: NSRect(x: 0, y: 0, width: size, height: size))
        wantsLayer = true
        setAccessibilityElement(false)
        let housing = CALayer()
        housing.frame = bounds
        housing.contents = NSImage(named: "FanHousing")?.cgImage(forProposedRect: nil, context: nil, hints: nil)
        layer?.addSublayer(housing)
        rotor.frame = bounds
        rotor.contents = Self.rotorImage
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
