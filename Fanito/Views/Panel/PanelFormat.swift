import Foundation
import os

/// 面板里数值与文字的统一格式
nonisolated enum PanelFormat {
    private struct FallbackFormatters: @unchecked Sendable {
        let file: ByteCountFormatter
        let memory: ByteCountFormatter
    }

    private static let units = ["KB", "MB", "GB", "TB", "PB", "EB"]
    private static let decimalDivisors: [Int64] = [
        1_000,
        1_000_000,
        1_000_000_000,
        1_000_000_000_000,
        1_000_000_000_000_000,
        1_000_000_000_000_000_000,
    ]
    private static let fallbackFormattersLock = OSAllocatedUnfairLock(initialState: FallbackFormatters(
        file: {
            let f = ByteCountFormatter()
            f.countStyle = .file
            f.isAdaptive = false
            return f
        }(),
        memory: {
            let f = ByteCountFormatter()
            f.countStyle = .memory
            f.isAdaptive = false
            return f
        }()
    ))

    private static var locale: Locale { FanitoLocalization.currentLanguage.locale }

    static func percent(_ value: Double) -> String {
        "\(Int(value.rounded()))%"
    }

    static func bytes(_ value: UInt64) -> String {
        FanitoByteFormatting.string(Int64(clamping: value), style: .memory, locale: locale)
    }

    /// 容量取三位有效数字（257 GB、2 TB），「已用 / 总共」放进标题行不换行；内存用 .memory 按 1024 进位
    static func capacity(_ value: Int64, style: ByteCountFormatter.CountStyle = .file) -> String {
        let clamped = max(0, value)
        guard Locale.current.decimalSeparator == ".", style == .file || style == .memory else {
            return fallbackCapacity(clamped, style: style)
        }

        if style == .file {
            return formatDecimalCapacity(clamped)
        }

        let base = 1024.0
        guard Double(clamped) >= base else {
            return fallbackCapacity(clamped, style: .memory)
        }

        var scaled = Double(clamped) / base
        var unitIndex = 0
        while scaled >= base, unitIndex < units.count - 1 {
            scaled /= base
            unitIndex += 1
        }
        // 999..1024 边界区间存在千分位（如 1,000 KB）与进位升档细节，交给缓存 Formatter 保证逐字符一致
        if scaled >= 999.0 {
            return fallbackCapacity(clamped, style: .memory)
        }

        var decimals = scaled < 10 ? 2 : (scaled < 100 ? 1 : 0)
        var rounded = roundHalfAway(scaled, decimals: decimals)
        if rounded >= 999.0 {
            return fallbackCapacity(clamped, style: .memory)
        }
        if decimals == 2, rounded >= 10 {
            decimals = 1
            rounded = roundHalfAway(scaled, decimals: decimals)
        } else if decimals == 1, rounded >= 100 {
            decimals = 0
            rounded = roundHalfAway(scaled, decimals: decimals)
        }

        return "\(FanitoByteFormatting.formatDecimal(rounded, maxDecimals: decimals)) \(units[unitIndex])"
    }

    /// `.file`（十进制）容量用纯整数除法舍入，彻底消除 `x.xx5` 十进制半值的 Double 精度偏差
    private static func formatDecimalCapacity(_ clamped: Int64) -> String {
        guard clamped >= 1_000, clamped < 999_000_000_000_000_000 else {
            return fallbackCapacity(clamped, style: .file)
        }

        var unitIndex = 0
        while unitIndex + 1 < decimalDivisors.count && clamped >= decimalDivisors[unitIndex + 1] {
            unitIndex += 1
        }
        let divisor = decimalDivisors[unitIndex]
        if clamped >= 999 * divisor {
            return fallbackCapacity(clamped, style: .file)
        }

        let decimals: Int
        let step: Int64
        if clamped < 10 * divisor {
            decimals = 2
            step = divisor / 100
        } else if clamped < 100 * divisor {
            decimals = 1
            step = divisor / 10
        } else {
            decimals = 0
            step = divisor
        }

        var scaled = clamped / step
        if (clamped % step) * 2 >= step {
            scaled += 1
        }

        // 四舍五入跨过 10 / 100 阈值时缩减一位小数，保持 3 位有效数字
        var finalDecimals = decimals
        if finalDecimals == 2, scaled >= 1_000 {
            let tenStep = divisor / 10
            scaled = clamped / tenStep
            if (clamped % tenStep) * 2 >= tenStep { scaled += 1 }
            finalDecimals = 1
        }
        if finalDecimals == 1, scaled >= 1_000 {
            scaled = clamped / divisor
            if (clamped % divisor) * 2 >= divisor { scaled += 1 }
            finalDecimals = 0
        }
        if finalDecimals == 0, scaled >= 999 {
            return fallbackCapacity(clamped, style: .file)
        }

        return "\(formatScaledInteger(scaled, decimals: finalDecimals)) \(units[unitIndex])"
    }

    private static func formatScaledInteger(_ scaled: Int64, decimals: Int) -> String {
        if decimals == 0 { return String(scaled) }
        let factor: Int64 = decimals == 1 ? 10 : 100
        let whole = scaled / factor
        let frac = scaled % factor
        if frac == 0 { return String(whole) }
        if decimals == 1 { return "\(whole).\(frac)" }
        if frac % 10 == 0 { return "\(whole).\(frac / 10)" }
        if frac < 10 { return "\(whole).0\(frac)" }
        return "\(whole).\(frac)"
    }

    private static func fallbackCapacity(_ value: Int64, style: ByteCountFormatter.CountStyle) -> String {
        fallbackFormattersLock.withLock { formatters in
            let formatter = style == .memory ? formatters.memory : formatters.file
            return formatter.string(fromByteCount: value)
        }
    }

    private static func roundHalfAway(_ value: Double, decimals: Int) -> Double {
        if decimals == 0 { return value.rounded() }
        let factor = decimals == 1 ? 10.0 : 100.0
        return (value * factor).rounded() / factor
    }

    static func rate(_ value: Double, showPerSecond: Bool = true) -> String {
        let bytes = FanitoByteFormatting.string(Int64(max(0, value)), style: .decimal, locale: locale)
        return showPerSecond ? bytes + "/s" : bytes
    }

    /// 转速不加千分位，写成 2148
    static func rpm(_ value: Double) -> String {
        "\(Int(value.rounded()))"
    }

    /// 1 GHz 起写成 2.81 GHz，以下写成 860 MHz
    static func frequency(_ megahertz: Double) -> String {
        megahertz >= 999.5 ? String(format: "%.2f GHz", megahertz / 1000) : "\(Int(megahertz.rounded())) MHz"
    }

    static func degrees(_ celsius: Double, unit: TemperatureUnit, showUnit: Bool = false) -> String {
        "\(unit.rounded(celsius))\(showUnit ? unit.symbol : "°")"
    }
}
