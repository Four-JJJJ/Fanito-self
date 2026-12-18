import AppKit
import QuartzCore

/// D3 波阵。整排亮点沿传输方向移动，上传时上下翻转整张蒙版。
final class MenuBarNetworkPulse: MenuBarMotionLayer {
    struct Placement {
        let origin: CGFloat
        let direction: MenuBarStrip.Transfer
        let bytesPerSecond: Double?
    }

    private static let resting = image(phase: nil)
    private static let wave: CAKeyframeAnimation = {
        let animation = CAKeyframeAnimation(keyPath: "contents")
        let count = 90
        animation.values = (0..<count).map { image(phase: CGFloat($0) / CGFloat(count)) }
        animation.calculationMode = .discrete
        animation.duration = 0.5
        animation.repeatCount = .infinity
        animation.beginTime = .leastNonzeroMagnitude
        return animation
    }()

    override init() {
        super.init()
        glyph.speed = 0
        glyph.frame = MenuBarIcon.rotorRect
        glyph.contents = Self.resting
        glyph.minificationFilter = .trilinear
        mask = glyph
    }

    override init(layer: Any) { super.init(layer: layer) }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func update(_ placement: Placement, isPaused: Bool, tint: CGColor, surface: MenuBarFanSurface) {
        frame = CGRect(origin: CGPoint(x: placement.origin, y: 0), size: MenuBarIcon.size)
        glyph.setAffineTransform(CGAffineTransform(scaleX: 1, y: placement.direction == .download ? 1 : -1))
        updateTint(tint, surface: surface)
        let rate = (placement.bytesPerSecond ?? 0) / 1_000_000
        let parked = rate <= 0 || surface == .inactiveMenuBar
        if parked {
            glyph.removeAnimation(forKey: "wave")
        } else if glyph.animation(forKey: "wave") == nil {
            glyph.add(Self.wave, forKey: "wave")
        }
        let cycles = 0.23 + 0.96 * log1p(75 * rate) / log1p(7500)
        updatePlayback(cyclesPerSecond: isPaused || parked ? 0 : cycles, parked: parked)
    }

    private static func image(phase: CGFloat?) -> CGImage {
        let context = CGContext(data: nil, width: 64, height: 64, bitsPerComponent: 8,
                                bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.translateBy(x: 0, y: 64)
        context.scaleBy(x: 2, y: -2)
        func ease(_ t: CGFloat) -> CGFloat {
            let u = min(1, max(0, t))
            return u * u * (3 - 2 * u)
        }
        func row(y: CGFloat, level: CGFloat, alpha: CGFloat) {
            for column in -2...2 {
                let distance = CGFloat(abs(column))
                let x = 16 + CGFloat(column) * 4.85
                let radius = (1.25 + 0.8 * level) * (1 - 0.095 * distance / 2)
                context.setFillColor(gray: 1, alpha: alpha * (1 - 0.15 * distance / 2))
                context.fillEllipse(in: CGRect(x: x - radius, y: y - distance * 4.05 - radius,
                                               width: 2 * radius, height: 2 * radius))
            }
        }
        if let phase {
            // 两排点浪前后衔接，进出边缘时渐隐。
            for index in 0...2 {
                let t = (CGFloat(index) + phase) / 2.55
                guard t < 1 else { continue }
                let edge = ease(t / 0.20) * ease((1 - t) / 0.19)
                row(y: 9.5 + 21 * t, level: ease(t / 0.73), alpha: edge * (0.44 + 0.56 * ease(t / 0.62)))
            }
        } else {
            row(y: 27.6, level: 1, alpha: 1)
            row(y: 17.4, level: 0.55, alpha: 0.54)
        }
        return context.makeImage()!
    }
}
