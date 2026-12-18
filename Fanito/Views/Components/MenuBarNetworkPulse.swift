import AppKit
import QuartzCore

/// D3 波阵。双层网速使用独立光点，上传时上下翻转整张蒙版。
final class MenuBarNetworkPulse: MenuBarMotionLayer {
    struct Placement {
        let origin: CGFloat
        let direction: MenuBarStrip.Transfer
        let bytesPerSecond: Double?
        var stacked = false
    }

    private static let rowCount = 4
    private static let spacing: CGFloat = 5.5
    private static let baseSpeed = 0.23 * 1.2
    private var speedChange: Task<Void, Never>?
    private var targetSpeed = 0.0
    private var stacked = false

    private static let resting = image(phase: nil)
    private static let streamResting = streamImage(phase: 0.32)
    private static let stream = animation(count: 270, duration: 3) { streamImage(phase: $0 * 3) }
    private static let wave = animation(count: 90, duration: 0.5 * spacing / (21.0 / 2.55)) { image(phase: $0) }

    private static func animation(count: Int, duration: Double, frame: (CGFloat) -> CGImage) -> CAKeyframeAnimation {
        let animation = CAKeyframeAnimation(keyPath: "contents")
        animation.values = (0..<count).map { frame(CGFloat($0) / CGFloat(count)) }
        animation.calculationMode = .discrete
        animation.duration = duration
        animation.repeatCount = .infinity
        animation.beginTime = .leastNonzeroMagnitude
        return animation
    }

    // 每颗点沿自己的路径匀速移动，亮度只取决于位置，循环时在不可见区交接。
    private static func streamImage(phase: CGFloat) -> CGImage {
        let context = CGContext(data: nil, width: 40, height: 44, bitsPerComponent: 8,
                                bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.scaleBy(x: 4, y: 4)
        let offsets: [CGFloat] = [0.21, 0.085, 0, 0.105, 0.245]
        for (lane, offset) in offsets.enumerated() {
            let k = CGFloat(lane - 2)
            let d = abs(k)
            for n in 0..<3 {
                let start = CGFloat(n) + offset + 0.045 * sin(2.27 * CGFloat(lane) + 2.09 * CGFloat(n))
                let u = (start + 3 - phase).truncatingRemainder(dividingBy: 3)
                guard u < 2.65 else { continue }
                let light = ease(u / 0.65) - 0.45 * ease((u - 1) / 0.65) - 0.55 * ease((u - 2) / 0.65)
                let x = 5 + k * (1.78 + 0.2 * u / 2.65)
                let y = -0.14 + 1.04 * d + 3.11 * u
                let size = (2 - 0.12 * d) * (1 - 0.14 * ease((u - 1) / 1.54))
                context.setFillColor(gray: 1, alpha: light * (1 - 0.055 * d))
                context.fillEllipse(in: CGRect(x: x - size / 2, y: y - size / 2, width: size, height: size))
            }
        }
        return context.makeImage()!
    }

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
        let enteringStack = !stacked && placement.stacked
        if stacked != placement.stacked {
            stacked = placement.stacked
            speedChange?.cancel()
            targetSpeed = 0
            updatePlayback(cyclesPerSecond: 0, parked: true)
            glyph.removeAnimation(forKey: "wave")
            glyph.contents = stacked ? Self.streamResting : Self.resting
            glyph.opacity = 1
        }
        let size = stacked ? CGSize(width: 10, height: 11) : MenuBarIcon.size
        let y: CGFloat = stacked && placement.direction == .upload ? 11 : 0
        frame = CGRect(origin: CGPoint(x: placement.origin, y: y), size: size)
        glyph.frame = bounds
        glyph.setAffineTransform(CGAffineTransform(scaleX: 1, y: placement.direction == .download ? 1 : -1))
        updateTint(tint, surface: surface)
        let rate = (placement.bytesPerSecond ?? 0) / 1_000_000
        let parked = (!stacked && rate <= 0) || surface == .inactiveMenuBar
        if parked {
            glyph.removeAnimation(forKey: "wave")
        } else if glyph.animation(forKey: "wave") == nil {
            if stacked { glyph.timeOffset = placement.direction == .upload ? 0.32 : 0.83 }
            glyph.add(stacked ? Self.stream : Self.wave, forKey: "wave")
        }
        if isPaused || parked {
            speedChange?.cancel()
            targetSpeed = 0
            updatePlayback(cyclesPerSecond: 0, parked: parked)
            if stacked { glyph.opacity = rate > 0 ? 1 : 0.57 }
        } else if stacked {
            let target = rate > 0 ? 0.9 + 1.82 * log1p(125 * rate) / log1p(3000) : 0
            if enteringStack {
                targetSpeed = target
                glyph.opacity = rate > 0 ? 1 : 0.57
                updatePlayback(cyclesPerSecond: target, parked: false)
            } else {
                if rate <= 0 && glyph.speed == 0 { glyph.opacity = 0.57 }
                adjustSpeed(to: target)
            }
        } else {
            adjustSpeed(to: Self.baseSpeed + 0.96 * log1p(75 * rate) / log1p(7500))
        }
    }

    private func adjustSpeed(to target: Double) {
        guard target != targetSpeed else { return }
        targetSpeed = target
        speedChange?.cancel()
        if glyph.speed == 0 && !stacked {
            updatePlayback(cyclesPerSecond: Self.baseSpeed, parked: false)
        }
        let start = Double(glyph.speed)
        // 只在速率变化时短暂插值。新读数从当前速度接续，避免跳帧。
        let steps = stacked ? 60 : 12
        speedChange = Task { @MainActor [weak self] in
            for step in 1...steps {
                do { try await Task.sleep(for: .milliseconds(16)) } catch { return }
                guard let self, !Task.isCancelled else { return }
                let t = Double(step) / Double(steps)
                let progress = stacked ? expm1(-4 * t) / expm1(-4) : Self.ease(t)
                let speed = step == steps ? target : start + (target - start) * progress
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                if stacked { glyph.opacity = Float(0.57 + 0.43 * Self.ease(speed / 0.88)) }
                updatePlayback(cyclesPerSecond: speed, parked: false)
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
