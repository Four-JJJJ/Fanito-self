import AppKit
import Combine
import QuartzCore

/// 菜单栏项目的静态图标：黑色模板图，由系统按菜单栏前景色着色。
enum MenuBarIcon {
    static let size = NSSize(width: 16, height: 16)
    static let fanSymbol = "fanblades"

    static func image(symbol: String) -> NSImage {
        // 风扇用面板里那个实心四叶风扇，不用系统的线条符号
        if symbol == fanSymbol { return fanImage }
        let configuration = NSImage.SymbolConfiguration(pointSize: 13, weight: .regular)
        guard let source = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
            .withSymbolConfiguration(configuration) else { return NSImage(size: size) }
        let image = NSImage(size: size, flipped: false) { bounds in
            let scale = min(bounds.width / source.size.width, bounds.height / source.size.height, 1)
            let drawn = NSSize(width: source.size.width * scale, height: source.size.height * scale)
            let rect = NSRect(x: bounds.midX - drawn.width / 2, y: bounds.midY - drawn.height / 2,
                              width: drawn.width, height: drawn.height)
            source.draw(in: rect)
            NSColor.black.set()
            rect.fill(using: .sourceIn)
            return true
        }
        image.isTemplate = true
        return image
    }

    private static let fanImage: NSImage = {
        let image = NSImage(size: size, flipped: false) { bounds in
            guard let context = NSGraphicsContext.current?.cgContext else { return false }
            FanBladesGraphic.drawTemplate(in: context, rect: bounds)
            return true
        }
        image.isTemplate = true
        return image
    }()

    static func cgImage(symbol: String, scale: CGFloat) -> CGImage? {
        let image = image(symbol: symbol)
        let context = CGContext(
            data: nil,
            width: Int(image.size.width * scale),
            height: Int(image.size.height * scale),
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )
        guard let context else { return nil }
        context.scaleBy(x: scale, y: scale)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
        image.draw(in: NSRect(origin: .zero, size: image.size))
        NSGraphicsContext.restoreGraphicsState()
        return context.makeImage()
    }
}

enum MenuBarFanSpeed {
    /// 每 2000 转 / 分钟转一圈每秒；超过 5200 转后不再加快，避免画面闪烁
    static func turnsPerSecond(rpm: Double) -> Double {
        guard rpm > 1 else { return 0 }
        return min(rpm / 2000, 2.6)
    }
}

/// 暂停菜单栏动画：屏幕休眠、会话切走、锁屏，以及系统开启「减少动态效果」
final class MenuBarMotionPlayback {
    static let shared = MenuBarMotionPlayback()

    @Published private(set) var isPaused = false

    private enum PauseReason: Hashable {
        case screen, session, lock, reduceMotion
    }

    private var reasons: Set<PauseReason> = []
    private var observers: [NSObjectProtocol] = []

    private init() {
        let workspace = NSWorkspace.shared.notificationCenter
        observe(workspace, NSWorkspace.screensDidSleepNotification, reason: .screen, pause: true)
        observe(workspace, NSWorkspace.screensDidWakeNotification, reason: .screen, pause: false)
        observe(workspace, NSWorkspace.sessionDidResignActiveNotification, reason: .session, pause: true)
        observe(workspace, NSWorkspace.sessionDidBecomeActiveNotification, reason: .session, pause: false)
        let distributed = DistributedNotificationCenter.default()
        observe(distributed, Notification.Name("com.apple.screenIsLocked"), reason: .lock, pause: true)
        observe(distributed, Notification.Name("com.apple.screenIsUnlocked"), reason: .lock, pause: false)
        observers.append(workspace.addObserver(
            forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.set(.reduceMotion, NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
            }
        })
        set(.reduceMotion, NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
    }

    private func observe(_ center: NotificationCenter, _ name: Notification.Name, reason: PauseReason, pause: Bool) {
        observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.set(reason, pause) }
        })
    }

    private func set(_ reason: PauseReason, _ pause: Bool) {
        if pause {
            reasons.insert(reason)
        } else {
            reasons.remove(reason)
        }
        let shouldPause = !reasons.isEmpty
        if isPaused != shouldPause { isPaused = shouldPause }
    }
}

struct MenuBarFanPlacement: Equatable {
    let symbol: String
    let origin: CGFloat
    let turnsPerSecond: Double
}

enum MenuBarFanSurface {
    case preview, activeMenuBar, inactiveMenuBar
}

final class MenuBarFanOverlayView: NSView {
    private let rotor = MenuBarFanLayer()
    private var surface = MenuBarFanSurface.preview

    init() {
        super.init(frame: .zero)
        setAccessibilityElement(false)
        wantsLayer = true
        layer?.addSublayer(rotor)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func update(_ placement: MenuBarFanPlacement?, isPaused: Bool, surface: MenuBarFanSurface = .preview) {
        self.surface = surface
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        rotor.isHidden = placement == nil
        if let placement {
            rotor.update(
                placement, scale: window?.backingScaleFactor ?? 1, tint: templateColor,
                isPaused: isPaused, surface: surface
            )
        }
        CATransaction.commit()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        rotor.updateTint(templateColor, surface: surface)
        CATransaction.commit()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        rotor.updateScale(window?.backingScaleFactor ?? 1)
    }

    /// 菜单栏是 vibrant 外观，在里面直接取 labelColor 会比菜单栏文字浅一截；按明暗取普通外观的文字色
    private var templateColor: CGColor {
        let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        var color: CGColor!
        NSAppearance(named: isDark ? .darkAqua : .aqua)?.performAsCurrentDrawingAppearance {
            color = NSColor.labelColor.cgColor
        }
        return color
    }
}

/// 背景色铺菜单栏前景色，用图标作蒙版；转动只改蒙版的旋转，转速交给图层时间。
private final class MenuBarFanLayer: CALayer {
    private let glyph = CALayer()
    private var symbol: String?
    private var scale: CGFloat = 0
    private var runningTint: CGColor?

    override init() {
        super.init()
        mask = glyph
        glyph.contentsGravity = .resize
        glyph.speed = 0
    }

    override init(layer: Any) {
        super.init(layer: layer)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func update(
        _ placement: MenuBarFanPlacement,
        scale: CGFloat,
        tint: CGColor,
        isPaused: Bool,
        surface: MenuBarFanSurface
    ) {
        frame = CGRect(origin: CGPoint(x: placement.origin, y: 0), size: MenuBarIcon.size)
        glyph.frame = bounds
        updateTint(tint, surface: surface)
        if symbol != placement.symbol {
            symbol = placement.symbol
            self.scale = 0
        }
        updateScale(scale)
        // 没焦点的菜单栏副本停在初始角度
        updatePlayback(turnsPerSecond: isPaused || surface == .inactiveMenuBar ? 0 : placement.turnsPerSecond,
                       parked: surface == .inactiveMenuBar)
    }

    func updateTint(_ tint: CGColor, surface: MenuBarFanSurface) {
        // 没焦点时图标变暗：系统复制菜单栏时读模型图层，所以模型保留暗色，
        // 实时显示的菜单栏用动画图层给出正常颜色。
        let modelTint = surface == .preview ? tint : tint.copy(alpha: tint.alpha * 0.36)
        if backgroundColor != modelTint { backgroundColor = modelTint }
        let liveTint = surface == .activeMenuBar ? tint : nil
        guard runningTint != liveTint else { return }
        runningTint = liveTint
        if let liveTint {
            let color = CABasicAnimation(keyPath: "backgroundColor")
            color.fromValue = liveTint
            color.toValue = liveTint
            color.duration = 1
            color.fillMode = .both
            color.isRemovedOnCompletion = false
            add(color, forKey: "activeMenuBarTint")
        } else {
            removeAnimation(forKey: "activeMenuBarTint")
        }
    }

    func updateScale(_ scale: CGFloat) {
        guard let symbol, self.scale != scale else { return }
        self.scale = scale
        glyph.contentsScale = scale
        glyph.contents = MenuBarIcon.cgImage(symbol: symbol, scale: scale)
        if glyph.animation(forKey: "spin") == nil {
            let spin = CABasicAnimation(keyPath: "transform.rotation.z")
            spin.fromValue = 0
            // 图层坐标向上，负角度才是屏幕上的顺时针
            spin.toValue = -2 * Double.pi
            spin.duration = 1
            spin.repeatCount = .infinity
            spin.isRemovedOnCompletion = false
            // 明确以图层本地时间为起点
            spin.beginTime = .leastNonzeroMagnitude
            glyph.add(spin, forKey: "spin")
        }
    }

    private func updatePlayback(turnsPerSecond: Double, parked: Bool) {
        let speed = Float(turnsPerSecond)
        if parked {
            glyph.speed = 0
            glyph.timeOffset = 0
            return
        }
        guard glyph.speed != speed else { return }
        // 换速度时从当前角度接着转，不跳变
        let now = CACurrentMediaTime()
        let phase = (now - glyph.beginTime) * Double(glyph.speed) + glyph.timeOffset
        glyph.beginTime = now
        glyph.timeOffset = phase
        glyph.speed = speed
    }
}
