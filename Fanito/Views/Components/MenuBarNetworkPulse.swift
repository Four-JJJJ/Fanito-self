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
    private var streamLoad: Task<Void, Never>?
    private var speedChange: Task<Void, Never>?
    private var waveCache: WaveCache?
    private var streamCache: StreamCache?
    private var targetSpeed = 0.0
    private var stacked = false

    private static let resting = image(phase: nil)
    private static let streamResting = streamImage(phase: 0.32)
    /// 偶数帧让半周期 timeOffset 精确落在 phase = 0.5 的静止图上。
    nonisolated private static let framesPerStep = 48

    private final class WaveCache {
        let animation: CAKeyframeAnimation
        init(_ animation: CAKeyframeAnimation) { self.animation = animation }
    }

    private final class StreamCache: @unchecked Sendable {
        let frames: [CGImage]
        init(_ frames: [CGImage]) { self.frames = frames }
    }

    // 多个菜单栏与设置预览共享同一份帧缓存；全部停播或销毁后由 ARC 自动释放，不永久常驻。
    @MainActor private static weak var sharedWave: WaveCache?
    @MainActor private static weak var sharedStream: StreamCache?
    @MainActor private static var pendingStreamLoad: Task<StreamCache, Never>?

    @MainActor static var hasCachedWaveFrames: Bool { sharedWave != nil }
    @MainActor static var hasCachedStreamFrames: Bool { sharedStream != nil }

    @MainActor
    private static func acquireWave() -> WaveCache {
        if let existing = sharedWave { return existing }
        let frames = (0..<framesPerStep).map { image(phase: CGFloat($0) / CGFloat(framesPerStep)) }
        let cache = WaveCache(animation(frames: frames, duration: 0.5 * spacing / (21.0 / 2.55)))
        sharedWave = cache
        return cache
    }

    @MainActor
    private static func acquireStream() async -> StreamCache {
        if let existing = sharedStream { return existing }
        let task: Task<StreamCache, Never>
        if let existing = pendingStreamLoad {
            task = existing
        } else {
            task = Task.detached(priority: .userInitiated) {
                StreamCache((0..<(3 * framesPerStep)).map { streamImage(phase: CGFloat($0) / CGFloat(framesPerStep)) })
            }
            pendingStreamLoad = task
        }
        let cache = await task.value
        if pendingStreamLoad == task { pendingStreamLoad = nil }
        if sharedStream == nil { sharedStream = cache }
        return sharedStream ?? cache
    }

    private static func animation(frames: [CGImage], duration: Double) -> CAKeyframeAnimation {
        let animation = CAKeyframeAnimation(keyPath: "contents")
        animation.values = frames
        animation.calculationMode = .discrete
        animation.duration = duration
        animation.repeatCount = .infinity
        animation.beginTime = .leastNonzeroMagnitude
        return animation
    }

    // 每颗点沿自己的路径匀速移动，亮度只取决于位置，循环时在不可见区交接。
    nonisolated private static func streamImage(phase: CGFloat) -> CGImage {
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
            removeWave()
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
            removeWave()
        } else if streamLoad == nil && glyph.animation(forKey: "wave") == nil {
            if stacked {
                glyph.timeOffset = placement.direction == .upload ? 0.32 : 0.83
                // 首次绘制在后台完成，所有预览和菜单栏共享同一组帧。
                streamLoad = Task { @MainActor [weak self] in
                    let cache = await Self.acquireStream()
                    guard let self, !Task.isCancelled else { return }
                    streamCache = cache
                    glyph.add(Self.animation(frames: cache.frames, duration: 3), forKey: "wave")
                    streamLoad = nil
                }
            } else {
                let cache = Self.acquireWave()
                waveCache = cache
                // 横排静止图在半周期，恢复时从同一帧接续。
                glyph.timeOffset = cache.animation.duration / 2
                glyph.add(cache.animation, forKey: "wave")
            }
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

    override func removeFromSuperlayer() {
        removeWave()
        speedChange?.cancel()
        speedChange = nil
        super.removeFromSuperlayer()
    }

    private func removeWave() {
        streamLoad?.cancel()
        streamLoad = nil
        glyph.removeAnimation(forKey: "wave")
        waveCache = nil
        streamCache = nil
    }

    private func adjustSpeed(to target: Double) {
        guard target != targetSpeed else { return }
        targetSpeed = target
        speedChange?.cancel()
        if glyph.speed == 0 && !stacked {
            updatePlayback(cyclesPerSecond: Self.baseSpeed, parked: false)
        }
        let start = Double(glyph.speed)
        // 直接切换的累计位移差不足一帧时，保留进度直接更新速度。
        if stacked && abs(target - start) * 0.24 < 1 / Double(Self.framesPerStep) {
            glyph.opacity = Float(0.57 + 0.43 * Self.ease(target / 0.88))
            updatePlayback(cyclesPerSecond: target, parked: false)
            return
        }
        // 光点由 Core Animation 连续播放。调速沿原曲线先密后疏，无需逐帧唤醒。
        let steps = 12
        let duration = stacked ? 0.96 : 0.192
        let began = ContinuousClock.now
        speedChange = Task { @MainActor [weak self, stacked] in
            for step in 1...steps {
                let fraction = Double(step) / Double(steps)
                let t = stacked ? fraction * fraction : fraction
                do { try await Task.sleep(until: began + .seconds(duration * t), clock: .continuous) }
                catch { return }
                guard let self, !Task.isCancelled else { return }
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

    nonisolated private static func ease(_ t: CGFloat) -> CGFloat {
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
