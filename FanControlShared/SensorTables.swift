import Foundation
import MachO
import os

/// App、服务和离线回放都从自身签名覆盖的只读段读取，不从用户路径加载。
nonisolated struct SensorTables: Sendable {
    private struct Catalog: Decodable, Sendable {
        let schema: Int
        let remoteUpdates: Bool
        let minimumOS: Int
        let startupGrace: TimeInterval
        let hotspotLimit: Double
        let profiles: [Chip]
        let fanKeys: [String: FanKey]
        let temperatures: Temperatures
    }

    private struct FanKey: Decodable, Sendable {
        let formats: [String: Int]
        let control: Bool
    }

    private struct Temperatures: Decodable, Sendable {
        struct UnknownGPU: Decodable, Sendable {
            let prefix: String
            let control: Bool
        }
        let formats: [String: Int]
        let unknownGPU: UnknownGPU
        let control: Bool
    }

    private struct Chip: Decodable, Sendable {
        let brands: [String]
        let cpuKeys: [String]
        let gpuKeys: [String]
        let packageKeys: [String]?
        let ssdKeys: [String]?
        let verified: [Verification]?
    }

    private struct Verification: Decodable, Sendable {
        let brand: String
        let model: String
        let minimumOS: Int
        let maximumOS: Int
        let fixture: String
        let hotspotKeys: [String]
        let formats: [String: Int]
        let startupGrace: TimeInterval
    }

    struct Profile: Sendable {
        let cpuKeys: [String]
        let gpuKeys: [String]
        let packageKeys: [String]
        let ssdKeys: [String]
        let hotspotKeys: [String]
        let hotspotLimit: Double
        let startupGrace: TimeInterval
        let fixture: String?
        fileprivate let formats: [String: Int]

        func acceptsTemperature(type: String, length: Int) -> Bool {
            formats[SensorTables.normalizedType(type)] == length
        }
    }

    private let catalog: Catalog?

    static let current: SensorTables = {
        var size: UInt = 0
        let image = #dsohandle.assumingMemoryBound(to: mach_header_64.self)
        guard let bytes = getsectiondata(image, "__TEXT", "__sensors", &size),
              let table = try? JSONDecoder().decode(Catalog.self, from: Data(bytes: bytes, count: Int(size))),
              table.schema == 1, !table.remoteUpdates else {
            Logger(subsystem: "com.seaony.Fanito", category: "sensors").fault("Embedded sensor table is unavailable")
            return SensorTables(catalog: nil)
        }
        return SensorTables(catalog: table)
    }()

    var startupGrace: TimeInterval { catalog?.startupGrace ?? 0 }
    var unknownGPUPrefix: String? {
        guard let gpu = catalog?.temperatures.unknownGPU, !gpu.control else { return nil }
        return gpu.prefix
    }

    var localProfile: Profile? {
        func read(_ name: String) -> String? {
            var size = 0
            guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 0 else { return nil }
            var bytes = [UInt8](repeating: 0, count: size)
            guard sysctlbyname(name, &bytes, &size, nil, 0) == 0 else { return nil }
            return String(decoding: bytes.prefix { $0 != 0 }, as: UTF8.self)
        }
        guard let brand = read("machdep.cpu.brand_string"), let model = read("hw.model") else { return nil }
        return profile(brand: brand, model: model)
    }

    func profile(brand: String, model: String, osMajor: Int = ProcessInfo.processInfo.operatingSystemVersion.majorVersion) -> Profile? {
        let family = brand.hasPrefix("Intel(R)") ? "Intel" : brand
        guard let catalog, osMajor >= catalog.minimumOS, catalog.temperatures.control,
              let chip = catalog.profiles.first(where: { $0.brands.contains(family) }) else { return nil }
        // 同代芯片的候选温度键可以复用，服务端保护证据不能跨机型、分型或系统版本复用。
        let verified = chip.verified?.first {
            $0.brand == brand && $0.model == model && osMajor >= $0.minimumOS && osMajor <= $0.maximumOS
        }
        return Profile(
            cpuKeys: chip.cpuKeys, gpuKeys: chip.gpuKeys, packageKeys: chip.packageKeys ?? [], ssdKeys: chip.ssdKeys ?? [],
            hotspotKeys: verified?.hotspotKeys ?? [], hotspotLimit: catalog.hotspotLimit,
            startupGrace: verified?.startupGrace ?? catalog.startupGrace, fixture: verified?.fixture,
            formats: verified?.formats ?? catalog.temperatures.formats
        )
    }

    /// 三字符类型在 SMC 里可能用空格或 NUL 补齐。夹具以十六进制保留不可打印的四字节码。
    static func normalizedType(_ type: String) -> String {
        if type.count == 10, type.hasPrefix("0x"), let code = UInt32(type.dropFirst(2), radix: 16) {
            var bytes = code.bigEndian
            return withUnsafeBytes(of: &bytes) { normalizedType(String(decoding: $0, as: UTF8.self)) }
        }
        if type.utf8.count == 4, type.last == " " || type.last == "\0" { return String(type.dropLast()) }
        return type
    }

    func acceptsTemperature(type: String, length: Int) -> Bool {
        catalog?.temperatures.formats[Self.normalizedType(type)] == length
    }

    func acceptsFan(key: String, type: String, length: Int) -> Bool {
        guard key.utf8.count == 4, key.hasPrefix("F"), !key.contains("#") else { return false }
        let pattern: String
        if let digit = key.utf8.dropFirst().first, (48...55).contains(digit) {
            pattern = "F#" + key.suffix(2)
        } else {
            pattern = key
        }
        guard let rule = catalog?.fanKeys[pattern], rule.control else { return false }
        return rule.formats[Self.normalizedType(type)] == length
    }
}
