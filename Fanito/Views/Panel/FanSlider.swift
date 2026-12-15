import AppKit

/// 手动模式只叠加刻度与拖动区域，竖条和填充由读数视图绘制。
final class FanSlider: NSSlider {
    private var startValue: Double?
    private var dragOffset: CGFloat = 0
    private var hovered = false { didSet { needsDisplay = true } }
    var dragging: Bool { startValue != nil }

    override init(frame: NSRect) {
        super.init(frame: frame)
        minValue = 0
        maxValue = 100
        isVertical = false
        numberOfTickMarks = 3
        allowsTickMarkValuesOnly = false
        wantsLayer = true
        isHidden = true
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .inVisibleRect, .activeAlways],
                                       owner: self, userInfo: nil))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func draw(_ dirtyRect: NSRect) {
        let center = bounds.midY
        (hovered ? FanitoPalette.foreground : FanitoPalette.foregroundSecondary).setFill()
        for index in 1...numberOfTickMarks {
            let x = bounds.width * CGFloat(index) / CGFloat(numberOfTickMarks + 1)
            NSBezierPath(roundedRect: NSRect(x: x - 0.5, y: center - 10, width: 1, height: 3),
                         xRadius: 0.5, yRadius: 0.5).fill()
        }
    }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .pointingHand)
    }

    override func mouseEntered(with event: NSEvent) { hovered = true }
    override func mouseExited(with event: NSEvent) { hovered = false }

    override func mouseDown(with event: NSEvent) {
        let x = convert(event.locationInWindow, from: nil).x
        startValue = doubleValue
        let centerX = min(max(bounds.width * doubleValue / 100, 1), bounds.width - 1)
        dragOffset = abs(x - centerX) <= 6 ? x - centerX : 0
        mouseDragged(with: event)
    }

    override func mouseDragged(with event: NSEvent) {
        guard dragging else { return }
        let x = convert(event.locationInWindow, from: nil).x - dragOffset
        let value = x <= 1 ? 0 : x >= bounds.width - 1 ? 100 : (x * 100 / bounds.width).rounded()
        guard value != doubleValue else { return }
        doubleValue = value
        sendAction(action, to: target)
    }

    override func mouseUp(with event: NSEvent) {
        guard let original = startValue else { return }
        mouseDragged(with: event)
        startValue = nil
        if doubleValue != original { sendAction(action, to: target) }
    }

    func cancelDrag() {
        startValue = nil
    }

    override func keyDown(with event: NSEvent) {
        switch event.specialKey {
        case .leftArrow, .downArrow: doubleValue = max(0, doubleValue - 1)
        case .rightArrow, .upArrow: doubleValue = min(100, doubleValue + 1)
        default: super.keyDown(with: event); return
        }
        sendAction(action, to: target)
    }
}

extension FanControlSection {
    static let linked = lockIcon("lock.fill", bodyCenter: 5)
    static let unlinked = lockIcon("lock.open.fill", bodyCenter: 4.5)

    private static func lockIcon(_ symbol: String, bodyCenter: CGFloat) -> NSImage? {
        guard let icon = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 10, weight: .medium)) else { return nil }
        // 开锁时锁梁向右伸出，按锁身对齐，切换时不挪动锁身。
        return NSImage(size: NSSize(width: 16, height: 16), flipped: false) { rect in
            icon.draw(at: NSPoint(x: rect.midX - bodyCenter, y: rect.midY - icon.size.height / 2),
                      from: .zero, operation: .sourceOver, fraction: 1)
            return true
        }
    }
}

/// 风扇在面板里的叫法：双风扇「左 / 右风扇」，单风扇「风扇」，更多时带序号
enum FanLabel {
    static func title(for fan: FanUsage, count: Int) -> String {
        switch count {
        case 1: FanitoLocalization.string("Fan")
        case 2: FanitoLocalization.string(fan.name)
        default: FanitoLocalization.format("Fan %d", fan.index + 1)
        }
    }
}
