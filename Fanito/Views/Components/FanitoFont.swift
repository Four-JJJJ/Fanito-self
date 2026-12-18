import AppKit
import CoreText

@MainActor
enum FanitoFont {
    private struct Key: Hashable {
        let size: CGFloat
        let weight: CGFloat
        let digits: Bool
    }

    private static var cache: [Key: NSFont] = [:]
    private(set) static var family = stored(in: .standard)

    static func stored(in defaults: UserDefaults) -> String {
        guard let name = defaults.string(forKey: PreferenceKey.fontFamily), supportsReadings(name) else { return "" }
        return name
    }

    static func select(_ name: String, defaults: UserDefaults = .standard) {
        guard name != family, name.isEmpty || supportsReadings(name) else { return }
        family = name
        cache.removeAll()
        if name.isEmpty {
            defaults.removeObject(forKey: PreferenceKey.fontFamily)
        } else {
            defaults.set(name, forKey: PreferenceKey.fontFamily)
        }
    }

    /// 按字体描述符过滤列表，不逐个实例化 NSFont 或读取字符集，避免把全系统字体 cmap 常驻进进程内存。
    static func options() -> [(String, String)] {
        let manager = NSFontManager.shared
        let collection = CTFontCollectionCreateFromAvailableFonts(nil)
        let descriptors = (CTFontCollectionCreateMatchingFontDescriptors(collection) as? [CTFontDescriptor]) ?? []
        var supported: Set<String> = []
        for descriptor in descriptors {
            guard let family = CTFontDescriptorCopyAttribute(descriptor, kCTFontFamilyNameAttribute) as? String,
                  !family.hasPrefix("."), !supported.contains(family),
                  descriptorSupportsReadings(descriptor) else { continue }
            supported.insert(family)
        }
        let installed = supported
            .map { ($0, manager.localizedName(forFamily: $0, face: nil)) }
            .sorted { $0.1.localizedStandardCompare($1.1) == .orderedAscending }
        return [("", FanitoLocalization.string("System font"))] + installed
    }

    private static func descriptorSupportsReadings(_ descriptor: CTFontDescriptor) -> Bool {
        if let traits = CTFontDescriptorCopyAttribute(descriptor, kCTFontTraitsAttribute) as? [CFString: Any],
           let raw = traits[kCTFontSymbolicTrait] as? UInt32 {
            let style = NSFontDescriptor.SymbolicTraits(rawValue: raw).intersection(.classMask)
            if style == .classSymbolic || style == .classOrnamentals { return false }
            if CTFontSymbolicTraits(rawValue: raw).contains(.traitColorGlyphs) { return false }
        }
        if let languages = CTFontDescriptorCopyAttribute(descriptor, kCTFontLanguagesAttribute) as? [String],
           !languages.isEmpty, !languages.contains(where: { $0 == "en" || $0.hasPrefix("en-") }) {
            return false
        }
        return true
    }

    /// 过滤符号字体。中文等缺字交给系统按字形回退。
    private static func supportsReadings(_ name: String) -> Bool {
        guard let font = NSFontManager.shared.font(withFamily: name, traits: [], weight: 5, size: 12) else { return false }
        let style = font.fontDescriptor.symbolicTraits.intersection(.classMask)
        guard style != .classSymbolic, style != .classOrnamentals else { return false }
        return font.coveredCharacterSet.isSuperset(of: CharacterSet(charactersIn: "0123456789Aa%"))
    }

    fileprivate static func resolve(size: CGFloat, weight: NSFont.Weight, digits: Bool) -> NSFont {
        let key = Key(size: size, weight: weight.rawValue, digits: digits)
        if let existing = cache[key] { return existing }
        let system = digits ? NSFont.monospacedDigitSystemFont(ofSize: size, weight: weight)
                            : NSFont.systemFont(ofSize: size, weight: weight)
        guard !family.isEmpty else { return system }
        let face = weight == .bold ? 9 : weight == .semibold ? 8 : weight == .medium ? 6 : 5
        guard var font = NSFontManager.shared.font(withFamily: family, traits: [], weight: face, size: size) else {
            return system
        }
        if digits {
            let descriptor = font.fontDescriptor.addingAttributes([.featureSettings: [[
                NSFontDescriptor.FeatureKey.typeIdentifier: kNumberSpacingType,
                .selectorIdentifier: kMonospacedNumbersSelector
            ]]])
            font = NSFont(descriptor: descriptor, size: size) ?? font
        }
        // 固定高度的读数、图例和菜单栏需留足上下空间，超宽数字也不能挤掉单位。
        let sample: NSString = "0123456789"
        let limit = sample.size(withAttributes: [.font: system])
        let measured = sample.size(withAttributes: [.font: font])
        let scale = min(1, limit.height / measured.height, digits ? limit.width / measured.width : 1)
        if scale < 1 { font = NSFont(descriptor: font.fontDescriptor, size: size * scale) ?? font }
        cache[key] = font
        return font
    }
}

extension NSFont {
    @MainActor static func fanito(ofSize size: CGFloat, weight: NSFont.Weight = .regular) -> NSFont {
        FanitoFont.resolve(size: size, weight: weight, digits: false)
    }

    @MainActor static func fanitoDigits(ofSize size: CGFloat, weight: NSFont.Weight = .regular) -> NSFont {
        FanitoFont.resolve(size: size, weight: weight, digits: true)
    }
}
