import Foundation

nonisolated enum ReadingQuality: String, Sendable {
    case measured, estimated, displayOnly, stale
}

nonisolated struct TemperatureReading: Sendable {
    let source: String
    let sensors: [TemperatureSensor]
    let value: Double
    let maximum: Double
    var count: Int { sensors.count }
    let stamp: SampleStamp
    var quality: ReadingQuality
    let deviceID: UInt64?

    init?(
        source: String, sensors: [TemperatureSensor],
        stamp: SampleStamp = .init(epoch: 0, sampleID: 0, capturedAt: 0),
        quality: ReadingQuality = .measured, deviceID: UInt64? = nil,
        range: ClosedRange<Double> = SensorLimits.temperature
    ) {
        let valid = sensors.filter { range.contains($0.valueCelsius) }
        guard let maximum = valid.map(\.valueCelsius).max() else { return nil }
        self.source = source
        self.sensors = valid
        self.value = valid.reduce(0) { $0 + $1.valueCelsius } / Double(valid.count)
        self.maximum = maximum
        self.stamp = stamp
        self.quality = quality
        self.deviceID = deviceID
    }

    static func battery(source: String, celsius: Double, stamp: SampleStamp) -> Self? {
        Self(source: source, sensors: [.init(name: "Battery", valueCelsius: celsius)], stamp: stamp, range: 0.01...100)
    }

    static func group(_ values: [Double], source: String, label: String, stamp: SampleStamp,
                      quality: ReadingQuality = .measured) -> Self? {
        Self(source: source, sensors: values.enumerated().map {
            TemperatureSensor(name: label + " " + String($0.offset), valueCelsius: $0.element)
        }, stamp: stamp, quality: quality)
    }

    static func single(
        source: String, name: String, value: Double,
        stamp: SampleStamp = .init(epoch: 0, sampleID: 0, capturedAt: 0),
        quality: ReadingQuality = .measured, deviceID: UInt64? = nil
    ) -> TemperatureReading? {
        TemperatureReading(
            source: source, sensors: [TemperatureSensor(name: name, valueCelsius: value)],
            stamp: stamp, quality: quality, deviceID: deviceID
        )
    }
}

nonisolated struct ThermalFrame: Sendable {
    let stamp: SampleStamp
    var cpu: TemperatureReading? = nil
    var gpu: TemperatureReading? = nil
    var ssd: TemperatureReading? = nil
    var battery: TemperatureReading? = nil
    var pressure: ThermalPressure? = nil
}

nonisolated struct SamplingDemand: Equatable, Sendable {
    var cpu = false
    var memory = false
    var gpu = false
    var network = false
    var disk = false
    var volume = false
    var power = false
    var ssd = false
    var chip = false
    var fans = false

    static let none = Self()
    static let all = Self(
        cpu: true, memory: true, gpu: true, network: true, disk: true, volume: true,
        power: true, ssd: true, chip: true, fans: true
    )
}
