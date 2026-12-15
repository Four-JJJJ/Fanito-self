import AppKit
import SwiftUI

/// 事件、快捷键和辅助功能留给 NSButton，SwiftUI 只画内容，不改变点击范围。
class FanitoButton: NSButton {
    private(set) var hovered = false

    func installFace<Content: View>(_ face: NSHostingView<Content>) {
        face.sizingOptions = []
        face.frame = bounds
        face.autoresizingMask = [.width, .height]
        face.setAccessibilityElement(false)
        addSubview(face)
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        super.hitTest(point) == nil ? nil : self
    }

    override func updateCell(_ cell: NSCell) {
        super.updateCell(cell)
        // 鼠标拖出再拖回和键盘按下都会通过 cell 更新高亮。
        needsLayout = true
    }

    override func mouseEntered(with event: NSEvent) { hovered = true; needsLayout = true }
    override func mouseExited(with event: NSEvent) { hovered = false; needsLayout = true }
    override func draw(_ dirtyRect: NSRect) {}
}

/// 面板按钮用淡底细边，只有整块面板使用系统玻璃。
final class PanelButton: FanitoButton {
    private let radius: CGFloat
    private let prominent: Bool
    private let handler: () -> Void
    var plain = false { didSet { needsLayout = true } }
    private let circleDiameter: CGFloat?
    var selected = false { didSet { needsLayout = true } }
    var pressScale: CGFloat = 0.97 { didSet { needsLayout = true } }
    private lazy var face = NSHostingView(rootView: label)

    init(title: String = "", symbol: String? = nil, size: CGFloat = 12, weight: NSFont.Weight = .semibold,
         radius: CGFloat = 7, circleDiameter: CGFloat? = nil, prominent: Bool = false, action: @escaping () -> Void) {
        self.radius = radius
        self.circleDiameter = circleDiameter
        self.prominent = prominent
        handler = action
        super.init(frame: .zero)
        isBordered = false
        setButtonType(.momentaryChange)
        self.title = title
        font = .fanito(ofSize: size, weight: weight)
        contentTintColor = FanitoPalette.foreground
        if let symbol {
            image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: size, weight: weight))
            imagePosition = title.isEmpty ? .imageOnly : .imageLeading
        }
        target = self
        self.action = #selector(invoke)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .inVisibleRect, .activeAlways],
                                       owner: self, userInfo: nil))
        sizeToFit()
        installFace(face)
    }

    required init?(coder: NSCoder) { nil }

    @objc private func invoke() { handler() }

    override func resetCursorRects() {
        if isEnabled { addCursorRect(visibleRect, cursor: .pointingHand) }
    }

    override func layout() {
        super.layout()
        if let diameter = circleDiameter {
            face.frame = NSRect(x: bounds.midX - diameter / 2, y: bounds.midY - diameter / 2,
                                width: diameter, height: diameter)
        }
        face.rootView = label
    }

    private var label: PanelButtonLabel {
        PanelButtonLabel(title: title, font: font!, image: image, trailing: imagePosition == .imageTrailing,
                         tint: contentTintColor ?? FanitoPalette.foreground, radius: radius, circleDiameter: circleDiameter, plain: plain,
                         prominent: prominent, selected: selected, enabled: isEnabled,
                         hovered: hovered && isEnabled && !selected, pressed: isHighlighted && isEnabled,
                         pressScale: pressScale)
    }
}

private struct PanelButtonLabel: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let title: String
    let font: NSFont
    let image: NSImage?
    let trailing: Bool
    let tint: NSColor
    let radius: CGFloat
    let circleDiameter: CGFloat?
    let plain, prominent, selected, enabled, hovered, pressed: Bool
    let pressScale: CGFloat

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: circleDiameter.map { $0 / 2 } ?? radius,
                                     style: circleDiameter == nil ? .continuous : .circular)
        HStack(spacing: 4) {
            if !trailing { icon }
            if !title.isEmpty {
                Text(verbatim: title)
                    .font(Font(font))
                    .lineLimit(1)
                    .contentTransition(.interpolate)
            }
            if trailing { icon }
        }
        .foregroundStyle(Color(nsColor: tint))
        .animation(reduceMotion ? nil : FanitoMotion.standard, value: selected)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background {
            if !plain {
                shape.fill(Color(nsColor: prominent ? FanitoPalette.chipSelected : hovered ? FanitoPalette.chipHover : FanitoPalette.chip))
                    .overlay(shape.strokeBorder(Color(nsColor: prominent ? FanitoPalette.chipSelectedBorder : FanitoPalette.panelLine), lineWidth: 0.5))
            }
            if plain || prominent {
                shape.fill(Color(nsColor: FanitoPalette.foreground).opacity(hovered ? (plain ? 0.08 : 0.07) : 0))
            }
        }
        .animation(reduceMotion ? nil : FanitoMotion.press, value: hovered)
        .scaleEffect(pressed && !reduceMotion ? pressScale : 1)
        .opacity(enabled ? (pressed ? 0.78 : 1) : 0.5)
        .animation(reduceMotion ? nil : FanitoMotion.press, value: pressed)
        .accessibilityHidden(true)
    }

    @ViewBuilder private var icon: some View {
        if let image { Image(nsImage: image).renderingMode(.template) }
    }
}
