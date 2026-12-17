import Foundation

nonisolated enum AppleChipSensors {
    /// "Apple M5 Pro" 的代数 5；"M1" 不会误配 "M10"
    static func generation(brand: String) -> Int? {
        guard brand.hasPrefix("Apple M") else { return nil }
        let rest = brand.dropFirst("Apple M".count)
        let digits = rest.prefix { $0.isASCII && $0.isNumber }
        guard !digits.isEmpty, rest.dropFirst(digits.count).first.map({ $0 == " " }) ?? true else { return nil }
        return Int(digits)
    }

    static func smcKeys(brand: String) -> (cpu: [String], gpu: [String])? {
        guard brand.hasPrefix("Apple "), let profile = SensorTables.current.profile(brand: brand, model: "") else {
            return nil
        }
        return (profile.cpuKeys, profile.gpuKeys)
    }

    static func smcTableSource(brand: String) -> String {
        if brand == "Apple A18 Pro" { return "SMC A18 Pro table" }
        guard let generation = generation(brand: brand) else { return "SMC table" }
        return "SMC M\(generation) table"
    }

    static func resolveCPU(
        hid: TemperatureReading?,
        keyTable: () -> TemperatureReading?,
        intel: () -> TemperatureReading?,
        tdie: () -> TemperatureReading?
    ) -> TemperatureReading? {
        hid ?? keyTable() ?? intel() ?? tdie()
    }

    static func resolveGPU(
        hid: TemperatureReading?,
        keyTable: () -> TemperatureReading?,
        intel: () -> TemperatureReading?
    ) -> TemperatureReading? {
        hid ?? keyTable() ?? intel()
    }

    static func unknownGPUKeys(_ keys: [String]) -> [String] {
        guard let prefix = SensorTables.current.unknownGPUPrefix else { return [] }
        var seen: Set<String> = []
        return keys.filter { $0.utf8.count == 4 && $0.hasPrefix(prefix) && seen.insert($0).inserted }
    }

    /// 新芯片不能套用相邻代际的键表。tdie 只作估算，自动发现的 GPU 不能参与调速。
    static func unknownReadings(
        tdie: [Double], gpu: [TemperatureSensor], stamp: SampleStamp
    ) -> (cpu: TemperatureReading?, gpu: TemperatureReading?) {
        (
            TemperatureReading.group(tdie, source: "PMU tdie", label: "CPU", stamp: stamp, quality: .estimated),
            TemperatureReading(source: "SMC Tg discovery", sensors: gpu, stamp: stamp, quality: .displayOnly)
        )
    }
}
