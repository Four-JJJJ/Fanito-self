import Foundation

/// 一次只读采集。保留所有键的目录，未确认用途的载荷可能包含设备标识，连读取都不做。
struct SensorFixture: Codable {
    struct Key: Codable {
        let name: String
        let type: String
        let bytes: [UInt8]?
    }

    nonisolated struct HID: Codable {
        let name: String?
        let celsius: Double?

        init(_ entry: [String: Any]) {
            // 外设可以自报任意 Product，只保留内置温度组和传感器编号。
            let product = entry["name"] as? String ?? ""
            let pattern = #"^(?:(?:[pe]ACC|GPU) MTR Temp|PMU t(?:die|dev)|NAND CH)(?: Sensor)?[ _-]?[0-9]{0,3}(?: temp)?\z"#
            name = product.range(of: pattern, options: .regularExpression) == nil ? nil : product
            let value = (entry["celsius"] as? NSNumber)?.doubleValue
            celsius = value.flatMap { $0.isFinite ? $0 : nil }
        }
    }

    struct Decision: Codable, Equatable {
        var cpuSource: String?
        var gpuSource: String?
        var temperature: Double?
        var targets: [Int: Float] = [:]
    }

    let version: Int
    let model: String
    let chip: String
    let osVersion: String
    let total: Int
    let keys: [Key]
    let hid: [HID]
    private(set) var baseline = Decision()

    static func capture() throws -> Data {
        guard let model = SystemSampler.sysctlString("hw.model"),
              let chip = SystemSampler.sysctlString("machdep.cpu.brand_string") else {
            throw CocoaError(.fileReadUnknown)
        }
        let smc = SMCSensorReader().enumerateKeys(readValue: permitsRawValue, include: { _ in true })
        let fixture = try Self(model: model, chip: chip, osVersion: FanitoSystemInfo.versionNumber,
                               smc: smc, hid: FanitoHIDTemperatureServiceReadings())
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(fixture)
    }

    init(model: String, chip: String, osVersion: String, smc: SMCSensorReader.Enumeration?, hid: [[String: Any]]) throws {
        guard let smc, smc.isComplete, smc.total > 0, smc.keys.count == smc.total else {
            throw CocoaError(.fileReadCorruptFile)
        }
        self.version = 1
        self.model = model
        self.chip = chip
        self.osVersion = osVersion
        self.total = smc.total
        self.keys = smc.keys.map { item in
            Key(name: item.name, type: item.type, bytes: Self.permitsRawBytes(item) ? item.bytes : nil)
        }
        self.hid = hid.map(HID.init)
        baseline = replay()
    }

    nonisolated static func permitsRawBytes(_ item: SMCSensorReader.KeyDump) -> Bool {
        guard permitsRawValue(item.name, item.type) else { return false }
        if item.bytes.isEmpty { return true }
        let width: Int = switch SensorTables.normalizedType(item.type) {
        case "ui8", "flag": 1
        case "ui16", "sp78", "fpe2": 2
        case "ioft": 8
        default: 4
        }
        return item.bytes.count == width
    }

    nonisolated static func permitsRawValue(_ name: String, _ type: String) -> Bool {
        let format = SensorTables.normalizedType(type)
        switch name {
        case "#KEY": return format == "ui32"
        case "PSTR": return ["flt", "ui8", "ui16", "ui32", "ioft", "sp78"].contains(format)
        case let key where key.hasPrefix("T"): return format == "flt" || format == "sp78"
        default:
            return [1, 2, 4].contains { SensorTables.current.acceptsFan(key: name, type: type, length: $0) }
        }
    }

    /// 记录当时版本的预期结果。回放时只用夹具中的输入，不查询当前机器的传感器和偏好。
    func replay() -> Decision {
        let os = osVersion.split(separator: ".").first.flatMap { Int($0) } ?? 0
        let profile = SensorTables.current.profile(brand: chip, model: model, osMajor: os)
        let index = Dictionary(keys.map { ($0.name, $0) }, uniquingKeysWith: { a, _ in a })
        func value(_ name: String) -> Double? {
            guard let key = index[name], let bytes = key.bytes, !bytes.isEmpty else { return nil }
            if name.hasPrefix("F") {
                guard SensorTables.current.acceptsFan(key: name, type: key.type, length: bytes.count) else { return nil }
            } else if let profile, !profile.acceptsTemperature(type: key.type, length: bytes.count) {
                return nil
            }
            return SMCSensorReader.decode(bytes: bytes, type: key.type)
        }
        func readings(_ prefix: String) -> [Double] {
            hid.compactMap { $0.name?.hasPrefix(prefix) == true ? $0.celsius : nil }
        }
        let stamp = SampleStamp(epoch: 1, sampleID: 1, capturedAt: 100)
        let pair = SystemSampler.resolveTemperatures(
            brand: chip, model: model, osMajor: os, stamp: stamp,
            hidCPU: readings("pACC MTR Temp") + readings("eACC MTR Temp"), hidGPU: readings("GPU MTR Temp"),
            tdie: { readings("PMU tdie") }, discoveredGPUKeys: { keys.map(\.name) }, readSMC: value
        )
        let frame = ThermalFrame(stamp: stamp, cpu: pair.cpu, gpu: pair.gpu)
        let curve = BuiltInCoolingPreset.balanced.factoryCurve
        let temperature = curve.observation(in: frame)?.celsius
        var result = Decision(cpuSource: pair.cpu?.source, gpuSource: pair.gpu?.source, temperature: temperature)
        guard let temperature, let count = value("FNum").flatMap(Int.init(exactly:)),
              (1...FanControlTiming.maximumFanCount).contains(count) else { return result }
        let percent = FanCurveControlTarget.percent(profile: curve, temperature: temperature, previous: nil, force: true)
        var targets: [Int: Float] = [:]
        for fan in 0..<count {
            guard let low = value("F\(fan)Mn"), let high = value("F\(fan)Mx"),
                  SensorLimits.isPlausibleFanSpeed(low), SensorLimits.isPlausibleFanSpeed(high), low < high else {
                return result
            }
            targets[fan] = Float(FanRPMScale.rpm(forPercent: percent, minimumRPM: low, maximumRPM: high))
        }
        result.targets = targets
        return result
    }
}
