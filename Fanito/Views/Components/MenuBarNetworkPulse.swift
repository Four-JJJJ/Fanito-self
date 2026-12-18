import AppKit
import QuartzCore

/// D3 脉冲合流。上传与下载共用透明蒙版，连同轨迹一起上下翻转。
final class MenuBarNetworkPulse: MenuBarMotionLayer {
    struct Placement {
        let origin: CGFloat
        let direction: MenuBarStrip.Transfer
        let bytesPerSecond: Double?
    }

    private static let frames = makeFrames(echo: false)
    private static let echoes = makeFrames(echo: true)
    private let echo = CALayer()

    override init() {
        super.init()
        glyph.speed = 0
        glyph.frame = MenuBarIcon.rotorRect
        mask = glyph
        for (layer, images) in [(CALayer(), Self.frames), (echo, Self.echoes)] {
            layer.frame = glyph.bounds
            layer.contents = images.first
            layer.minificationFilter = .trilinear
            glyph.addSublayer(layer)
            let flow = CAKeyframeAnimation(keyPath: "contents")
            flow.values = images
            flow.calculationMode = .discrete
            flow.duration = 1
            flow.repeatCount = .infinity
            flow.beginTime = .leastNonzeroMagnitude
            layer.add(flow, forKey: "pulse")
        }
    }

    override init(layer: Any) { super.init(layer: layer) }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func update(_ placement: Placement, isPaused: Bool, tint: CGColor, surface: MenuBarFanSurface) {
        frame = CGRect(origin: CGPoint(x: placement.origin, y: 0), size: MenuBarIcon.size)
        glyph.setAffineTransform(CGAffineTransform(scaleX: 1, y: placement.direction == .download ? 1 : -1))
        updateTint(tint, surface: surface)
        let rate = (placement.bytesPerSecond ?? 0) / 1_000_000
        // 按画板的对数曲线调速，较高流量还会点亮尾随的短脉冲。
        let intensity = log1p(10 * rate)
        let cycles = 1.0 / 3 + intensity / (log(186) + log(2.52))
        echo.opacity = Float(Self.ease((intensity / log(1001) - 0.1) / 0.69))
        glyph.opacity = rate > 0 ? 1 : 0.66
        let parked = rate <= 0 || surface == .inactiveMenuBar
        updatePlayback(cyclesPerSecond: isPaused || parked ? 0 : cycles, parked: parked)
    }

    private static func ease(_ t: CGFloat) -> CGFloat {
        let u = min(1, max(0, t))
        return u * u * (3 - 2 * u)
    }

    // 一次生成一个周期，菜单栏副本和设置预览复用，不逐帧更新按钮图片。
    private static func makeFrames(echo: Bool) -> [CGImage] {
        let count = 90
        let space = CGColorSpaceCreateDeviceRGB()
        return (0..<count).map { frame in
            let context = CGContext(data: nil, width: 64, height: 64, bitsPerComponent: 8,
                                    bytesPerRow: 0, space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            context.translateBy(x: 0, y: 64)
            context.scaleBy(x: 2, y: -2)
            context.setLineCap(.round)
            context.setLineJoin(.round)
            draw(in: context, phase: CGFloat(frame) / CGFloat(count) + 0.168, echo: echo)
            return context.makeImage()!
        }
    }

    private static func draw(in context: CGContext, phase: CGFloat, echo: Bool) {
        for lane in -1...1 {
            let i = CGFloat(lane)
            func point(_ t: CGFloat) -> CGPoint {
                let bend = sin(2 * .pi * (t - 0.1))
                let mid = 16 + 1.75 * bend
                let raw = 16 + i * (10.4 - 5.3 * ease(t)) + (lane == 0 ? 1.75 : 2.8) * bend
                let x = raw + (mid - raw) * ease((t - 0.22) / 0.51) + 1.08 * ease((t - 0.44) / 0.42)
                return CGPoint(x: x, y: 2.55 + 26.9 * t)
            }
            func fade(_ t: CGFloat, edge: CGFloat) -> CGFloat {
                let side = lane == 0 ? 1 : 1 - ease((t - 0.62) / 0.12)
                return side * ease(t / edge) * ease((1 - t) / edge)
            }
            func stroke(_ path: CGPath, _ width: CGFloat, _ alpha: CGFloat) {
                context.setStrokeColor(gray: 1, alpha: alpha)
                context.setLineWidth(width)
                context.addPath(path)
                context.strokePath()
            }
            func packet(_ t: CGFloat, length: CGFloat, width: CGFloat, opacity: CGFloat) {
                let power = opacity * fade(t, edge: 0.155)
                let path = CGMutablePath()
                path.move(to: point(max(0, t - length)))
                for step in 1...3 { path.addLine(to: point(max(0, t - length + length * CGFloat(step) / 3))) }
                stroke(path, width + 2, power * 0.09)
                stroke(path, width, power)
            }
            let head = phase + CGFloat(lane + 1) * 0.303
            func time(_ lag: CGFloat) -> CGFloat { head - lag - floor(head - lag) }
            if echo {
                packet(time(0.619), length: 0.087, width: 3.2654, opacity: 0.88)
                continue
            }
            // 两条外侧光纤在合流处淡出，避免三条线叠亮。
            let path = CGMutablePath()
            path.move(to: point(0))
            for step in 1...36 { path.addLine(to: point(CGFloat(step) / 36)) }
            if lane == 0 {
                stroke(path, 2.2, 0.42)
            } else {
                context.saveGState()
                context.addPath(path)
                context.setLineWidth(2.2)
                context.replacePathWithStrokedPath()
                context.clip()
                let gradient = CGGradient(colorSpace: CGColorSpaceCreateDeviceGray(),
                                          colorComponents: [1, 0.42, 1, 0], locations: [0, 1], count: 2)!
                context.drawLinearGradient(gradient, start: CGPoint(x: 0, y: point(0.62).y),
                                           end: CGPoint(x: 0, y: point(0.74).y), options: .drawsBeforeStartLocation)
                context.restoreGState()
            }
            packet(time(0), length: 0.129, width: 4.4, opacity: 1)
            packet(time(0.244), length: 0.052, width: 3.5137, opacity: 0.75)
            for (t, radius, opacity) in [(time(0), 2.1505, 0.94), (time(0.404), 1.537, 0.5)] {
                let center = point(t)
                let light = fade(t, edge: 0.145) * opacity
                context.setShadow(offset: .zero, blur: 2.6, color: CGColor(gray: 1, alpha: light * 0.5))
                context.setFillColor(gray: 1, alpha: light)
                context.fillEllipse(in: CGRect(x: center.x - radius, y: center.y - radius,
                                               width: 2 * radius, height: 2 * radius))
                context.setShadow(offset: .zero, blur: 0, color: nil)
            }
        }
    }
}
