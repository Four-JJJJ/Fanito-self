import AppKit
import Combine
import QuartzCore

/// 菜单栏和静态预览共用面板的五叶轮廓，只保留轴心。
enum MenuBarIcon {
    static let size = NSSize(width: 16, height: 16)
    static let rotorRect = CGRect(origin: .zero, size: size)
    static let hub = CGPath(ellipseIn: rotorRect.insetBy(dx: 6.5, dy: 6.5), transform: nil)

    static func fanImage(side: CGFloat) -> NSImage {
        let rotor = FanReadoutGraphic.rotorImage
        let image = NSImage(size: NSSize(width: side, height: side), flipped: false) { bounds in
            guard let context = NSGraphicsContext.current?.cgContext, let rotor else { return false }
            context.saveGState()
            context.scaleBy(x: bounds.width / size.width, y: bounds.height / size.height)
            context.setFillColor(gray: 0, alpha: 1)
            context.addPath(hub)
            context.fillPath()
            context.clip(to: rotorRect, mask: rotor)
            context.fill(rotorRect)
            context.restoreGState()
            return true
        }
        image.isTemplate = true
        return image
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
    let origin: CGFloat
    let turnsPerSecond: Double
}

enum MenuBarFanSurface {
    case preview, activeMenuBar, inactiveMenuBar
}

final class MenuBarMotionOverlayView: NSView {
    private let rotor = MenuBarFanLayer()
    private var pulses: [MenuBarStrip.Transfer: MenuBarNetworkPulse] = [:]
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

    func update(_ placement: MenuBarFanPlacement?, network: [MenuBarNetworkPulse.Placement] = [],
                isPaused: Bool, surface: MenuBarFanSurface = .preview) {
        self.surface = surface
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for key in pulses.keys where !network.contains(where: { $0.direction == key }) {
            pulses.removeValue(forKey: key)?.removeFromSuperlayer()
        }
        for flow in network {
            let pulse = pulses[flow.direction] ?? MenuBarNetworkPulse()
            if pulse.superlayer == nil {
                layer?.addSublayer(pulse)
                pulses[flow.direction] = pulse
            }
            pulse.update(flow, isPaused: isPaused, tint: templateColor, surface: surface)
        }
        rotor.isHidden = placement == nil
        if let placement {
            rotor.update(
                placement, scale: window?.backingScaleFactor ?? 1, tint: templateColor,
                isPaused: isPaused, surface: surface
            )
            rotor.frame.origin.y = bounds.midY - rotor.bounds.midY
        }
        CATransaction.commit()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        rotor.updateTint(templateColor, surface: surface)
        for pulse in pulses.values { pulse.updateTint(templateColor, surface: surface) }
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

class MenuBarMotionLayer: CALayer {
    let glyph = CALayer()
    private var runningTint: CGColor?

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

    func updatePlayback(cyclesPerSecond: Double, parked: Bool) {
        let speed = Float(cyclesPerSecond)
        if parked {
            glyph.speed = 0
            glyph.timeOffset = 0
            return
        }
        guard glyph.speed != speed else { return }
        // 调速时从当前进度继续，不跳变
        let now = CACurrentMediaTime()
        let phase = (now - glyph.beginTime) * Double(glyph.speed) + glyph.timeOffset
        glyph.beginTime = now
        glyph.timeOffset = phase
        glyph.speed = speed
    }
}

/// 轴心固定，只有蒙版里的叶片随转速旋转。
private final class MenuBarFanLayer: MenuBarMotionLayer {
    private let hub = CAShapeLayer()

    override init() {
        super.init()
        hub.frame = MenuBarIcon.rotorRect
        hub.path = MenuBarIcon.hub
        mask = hub
        glyph.frame = MenuBarIcon.rotorRect
        glyph.contents = FanReadoutGraphic.rotorImage
        glyph.minificationFilter = .trilinear
        hub.addSublayer(glyph)
        glyph.speed = 0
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
        updateTint(tint, surface: surface)
        updateScale(scale)
        // 没焦点的菜单栏副本停在初始角度
        updatePlayback(cyclesPerSecond: isPaused || surface == .inactiveMenuBar ? 0 : placement.turnsPerSecond,
                       parked: surface == .inactiveMenuBar)
    }

    func updateScale(_ scale: CGFloat) {
        guard hub.contentsScale != scale else { return }
        hub.contentsScale = scale
        glyph.contentsScale = scale
    }
}
