import AppKit
import QuartzCore

/// D3 波阵。整排亮点沿传输方向移动，上传时上下翻转整张蒙版。
final class MenuBarNetworkPulse: MenuBarMotionLayer {
    struct Placement {
        let origin: CGFloat
        let direction: MenuBarStrip.Transfer
        let bytesPerSecond: Double?
    }

    private static let rowCount = 4
    private static let spacing: CGFloat = 5.5
    private static let baseSpeed = 0.23 * 1.2
    private var speedChange: Task<Void, Never>?
    private var targetSpeed = 0.0

    private static let resting = image(phase: nil)
    private static let wave: CAKeyframeAnimation = {
        let animation = CAKeyframeAnimation(keyPath: "contents")
        let count = 90
        animation.values = (0..<count).map { image(phase: CGFloat($0) / CGFloat(count)) }
        animation.calculationMode = .discrete
        // 每周期平移一排。按原版每秒移动的距离换算，避免缩小间距后反而变慢。
        animation.duration = 0.5 * spacing / (21.0 / 2.55)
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
        let cycles = Self.baseSpeed + 0.96 * log1p(75 * rate) / log1p(7500)
        if isPaused || parked {
            speedChange?.cancel()
            targetSpeed = 0
            updatePlayback(cyclesPerSecond: 0, parked: parked)
        } else {
            adjustSpeed(to: cycles)
        }
    }

    private func adjustSpeed(to target: Double) {
        guard target != targetSpeed else { return }
        targetSpeed = target
        speedChange?.cancel()
        if glyph.speed == 0 {
            updatePlayback(cyclesPerSecond: Self.baseSpeed, parked: false)
        }
        let start = Double(glyph.speed)
        // 只在速率变化时短暂插值。新读数从当前速度接续，避免跳帧。
        speedChange = Task { @MainActor [weak self] in
            for step in 1...12 {
                do { try await Task.sleep(for: .milliseconds(16)) } catch { return }
                guard let self, !Task.isCancelled else { return }
                let progress = Self.ease(Double(step) / 12)
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                updatePlayback(cyclesPerSecond: start + (target - start) * progress, parked: false)
                CATransaction.commit()
            }
        }
    }

    private static func ease(_ t: CGFloat) -> CGFloat {
        let u = min(1, max(0, t))
        return u * u * (3 - 2 * u)
    }

    private static func image(phase: CGFloat?) -> CGImage {
        let context = CGContext(data: nil, width: 64, height: 64, bitsPerComponent: 8,
                                bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.translateBy(x: 0, y: 64)
        context.scaleBy(x: 2, y: -2)
        func row(y: CGFloat, level: CGFloat, alpha: CGFloat) {
            for column in -2...2 {
                let distance = CGFloat(abs(column))
                let x = 16 + CGFloat(column) * 4.85
                let radius = (1.16 + 0.6 * level) * (1 - 0.095 * distance / 2)
                context.setFillColor(gray: 1, alpha: alpha * (1 - 0.15 * distance / 2))
                context.fillEllipse(in: CGRect(x: x - radius, y: y - distance * 3.55 - radius,
                                               width: 2 * radius, height: 2 * radius))
            }
        }
        // 静止时四排都在画面内；运动时整排进出，前端更亮。
        for index in 0..<rowCount {
            let offset = CGFloat(index) + (phase ?? 0.5)
            let t = offset / CGFloat(rowCount)
            let edge = ease(t / 0.115) * ease((1 - t) / 0.115)
            row(y: 8.4 + spacing * offset, level: ease(t / 0.84),
                alpha: edge * (0.32 + 0.68 * ease(t / 0.85)))
        }
        return context.makeImage()!
    }
}
