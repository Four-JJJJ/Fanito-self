import AppKit
import SwiftUI

enum FanitoMotion {
    static let press = Animation.easeOut(duration: 0.12)
    static let standard = Animation.spring(response: 0.32, dampingFraction: 0.86)
    static let disclosure = Animation.spring(response: 0.3, dampingFraction: 0.9)

    static func reorder(_ view: NSView, to next: NSRect, animated: Bool) {
        guard view.frame != next else { return }
        let origin = view.layer?.presentation()?.frame.origin ?? view.frame.origin
        view.frame = next
        guard animated, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else {
            view.layer?.removeAnimation(forKey: "reorder")
            return
        }
        let slide = CASpringAnimation(keyPath: "position")
        slide.isAdditive = true
        slide.fromValue = NSValue(point: NSPoint(x: origin.x - next.minX, y: origin.y - next.minY))
        slide.toValue = NSValue(point: .zero)
        slide.stiffness = 158
        slide.damping = 23
        slide.duration = 0.5
        view.layer?.add(slide, forKey: "reorder")
    }

    static func applyDisclosure(_ view: NSView, shown: Bool) {
        let size = view.frame.size
        let scale: CGFloat = shown ? 1 : 0.985
        view.bounds = NSRect(x: (size.width - size.width / scale) / 2, y: 0,
                             width: size.width / scale, height: size.height / scale)
        view.alphaValue = shown ? 1 : 0
    }

    static func setManualControls(_ controls: [NSView], visible: Bool, animated: Bool) {
        guard animated else {
            for view in controls {
                view.isHidden = !visible
                applyDisclosure(view, shown: true)
            }
            return
        }
        for view in controls where view.isHidden {
            applyDisclosure(view, shown: false)
            view.isHidden = false
        }
        NSAnimationContext.animate(disclosure) {
            for view in controls { applyDisclosure(view, shown: visible) }
        } completion: {
            for view in controls where view.alphaValue == 0 { view.isHidden = true }
        }
    }
}

private struct FanitoNumericTransition: ViewModifier {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let value: String

    @ViewBuilder
    func body(content: Content) -> some View {
        if reduceMotion {
            content
        } else {
            content
                .contentTransition(.numericText())
                .environment(\.contentTransitionAddsDrawingGroup, true)
                .animation(.easeOut(duration: 0.24), value: value)
        }
    }
}

extension View {
    func fanitoNumericTransition(_ value: String) -> some View {
        modifier(FanitoNumericTransition(value: value))
    }
}

struct NumericReadout: View {
    let font: NSFont
    let color: NSColor
    let value: String

    var body: some View {
        Text(verbatim: value)
            .font(Font(font))
            .foregroundStyle(Color(nsColor: color))
            .lineLimit(1)
            .fanitoNumericTransition(value)
            // 面板按 NSTextField 左右各 2pt 的文字边距定位，提醒阈值在固定宽度内靠右。
            .padding(.horizontal, 2)
            .frame(maxWidth: .infinity, alignment: .trailing)
    }
}

final class NumericLabel: NSHostingView<NumericReadout> {
    var stringValue: String { rootView.value }

    convenience init(font: NSFont, color: NSColor = FanitoPalette.foreground) {
        self.init(rootView: NumericReadout(font: font, color: color, value: ""))
        sizingOptions = [.intrinsicContentSize]
    }

    func setNumericText(_ value: String, color: NSColor? = nil, fit: Bool = true) {
        let nextColor = color ?? rootView.color
        guard value != rootView.value || nextColor != rootView.color else { return }
        rootView = NumericReadout(font: rootView.font, color: nextColor, value: value)
        if fit { setFrameSize(intrinsicContentSize) }
    }
}
