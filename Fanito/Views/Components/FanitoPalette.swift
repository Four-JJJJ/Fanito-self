import AppKit

enum FanitoPalette {
    static let panel = adaptive(light: rgb(0xF1F1F4), dark: rgb(0x0A0A0C))
    static let card = adaptive(light: rgb(0xFFFFFF), dark: rgb(0x17171A))
    static let cardHover = adaptive(light: rgb(0xF4F4F7), dark: rgb(0x1D1D21))
    static let inset = adaptive(light: rgb(0xF4F4F7), dark: rgb(0x101012))
    static let insetSecondary = adaptive(light: rgb(0xF7F7F9), dark: rgb(0x141416))
    static let control = adaptive(light: rgb(0xEAEAEF), dark: rgb(0x1C1C1F))
    static let controlHover = adaptive(light: rgb(0xE0E0E6), dark: rgb(0x26262A))

    static let foreground = adaptive(light: rgb(0x16161A), dark: rgb(0xFFFFFF))
    static let foregroundSecondary = adaptive(
        light: rgb(0x000000, alpha: 0.68),
        dark: rgb(0xFFFFFF, alpha: 0.60)
    )
    static let foregroundTertiary = adaptive(
        light: rgb(0x000000, alpha: 0.52),
        dark: rgb(0xFFFFFF, alpha: 0.45)
    )
    static let foregroundQuaternary = adaptive(
        light: rgb(0x000000, alpha: 0.38),
        dark: rgb(0xFFFFFF, alpha: 0.35)
    )
    static let track = adaptive(
        light: rgb(0x000000, alpha: 0.10),
        dark: rgb(0xFFFFFF, alpha: 0.12)
    )
    static let line = adaptive(
        light: rgb(0x000000, alpha: 0.09),
        dark: rgb(0xFFFFFF, alpha: 0.05)
    )
    static let panelLine = adaptive(
        light: rgb(0x000000, alpha: 0.09),
        dark: rgb(0xFFFFFF, alpha: 0.09)
    )
    /// 面板玻璃底的压暗层：系统给菜单栏窗口的是不分明暗的透明玻璃，暗色要靠这层压暗；亮色不加
    static let panelDimming = adaptive(
        light: rgb(0xFFFFFF, alpha: 0),
        dark: rgb(0x1A1A20, alpha: 0.56)
    )
    /// 磨砂控件：底槽、悬停、选中段和选中段的细边
    static let chip = adaptive(
        light: rgb(0xFFFFFF, alpha: 0.55),
        dark: rgb(0xFFFFFF, alpha: 0.07)
    )
    static let chipHover = adaptive(
        light: rgb(0xFFFFFF, alpha: 0.8),
        dark: rgb(0xFFFFFF, alpha: 0.11)
    )
    static let chipSelected = adaptive(
        light: rgb(0xFFFFFF, alpha: 1),
        dark: rgb(0xFFFFFF, alpha: 0.20)
    )
    static let chipSelectedBorder = adaptive(
        light: rgb(0x000000, alpha: 0.06),
        dark: rgb(0xFFFFFF, alpha: 0.22)
    )
    static let footerLine = adaptive(
        light: rgb(0x000000, alpha: 0.09),
        dark: rgb(0xFFFFFF, alpha: 0.07)
    )

    static let blue = rgb(0x0A84FF)
    static let pink = rgb(0xFF375F)
    static let cyan = rgb(0x32ADE6)
    static let orange = rgb(0xFF9F0A)
    static let purple = rgb(0xBF5AF0)
    static let red = rgb(0xFF453A)
    static let yellow = adaptive(light: rgb(0xB8860B), dark: rgb(0xFFD60A))
    /// 中度降频的提醒色：系统橙在亮色背景上做小字太浅，亮色压深一档
    static let warning = adaptive(light: rgb(0xC8650A), dark: rgb(0xFF9F0A))

    private static func adaptive(light: NSColor, dark: NSColor) -> NSColor {
        NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light
        }
    }

    private static func rgb(_ hex: UInt32, alpha: CGFloat = 1) -> NSColor {
        NSColor(
            srgbRed: CGFloat((hex >> 16) & 0xFF) / 255,
            green: CGFloat((hex >> 8) & 0xFF) / 255,
            blue: CGFloat(hex & 0xFF) / 255,
            alpha: alpha
        )
    }
}

extension NSColor {
    func opacity(_ value: Double) -> NSColor {
        withAlphaComponent(alphaComponent * value)
    }
}
