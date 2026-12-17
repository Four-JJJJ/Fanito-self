import Foundation

enum FanAggregation: String, Codable, CaseIterable, Sendable {
    case average, hottest

    func celsius(_ reading: TemperatureReading) -> Double {
        self == .average ? reading.value : reading.maximum
    }
}

struct FanCurveObservation: Sendable {
    let celsius: Double
    let stamp: SampleStamp
    let source: String
    let isEstimated: Bool
    let deviceID: UInt64?
    let overheating: Bool
}

/// 设备 ID 只在本次运行内有效。自动切换来源或重试不能替用户确认另一块盘。
struct SSDControlBinding {
    private var deviceID: UInt64?

    mutating func accepts(_ observation: FanCurveObservation, explicit: Bool) -> Bool {
        guard let id = observation.deviceID else { return true }
        guard deviceID == nil || deviceID == id || explicit else { return false }
        deviceID = id
        return true
    }
}

private extension ThermalFrame {
    func eligible(_ reading: TemperatureReading?) -> TemperatureReading? {
        guard let reading, reading.stamp.epoch == stamp.epoch,
              reading.quality == .measured || reading.quality == .estimated else { return nil }
        return reading
    }

    var internalSSD: TemperatureReading? {
        guard let ssd = eligible(ssd), ssd.quality == .measured, ssd.deviceID != nil else { return nil }
        return ssd
    }

    func hotterChip(_ aggregation: FanAggregation) -> TemperatureReading? {
        [eligible(cpu), eligible(gpu)].compactMap { $0 }.max { aggregation.celsius($0) < aggregation.celsius($1) }
    }
}

/// 温度读数：曲线 X 轴的输入，由每次采样的快照换算而来。
struct FanTemperatureReading: Equatable, Sendable {
    var cpuCelsius: Double?
    var gpuCelsius: Double?
    var ssdCelsius: Double?
    var batteryCelsius: Double?

    nonisolated init(
        cpuCelsius: Double? = nil,
        gpuCelsius: Double? = nil,
        ssdCelsius: Double? = nil,
        batteryCelsius: Double? = nil
    ) {
        self.cpuCelsius = cpuCelsius
        self.gpuCelsius = gpuCelsius
        self.ssdCelsius = ssdCelsius
        self.batteryCelsius = batteryCelsius
    }

    init(snapshot: SystemSnapshot, aggregation: FanAggregation = .hottest) {
        let frame = snapshot.thermalFrame
        self.init(
            cpuCelsius: frame.flatMap { $0.eligible($0.cpu) }.map(aggregation.celsius),
            gpuCelsius: frame.flatMap { $0.eligible($0.gpu) }.map(aggregation.celsius),
            ssdCelsius: frame?.internalSSD.map(aggregation.celsius),
            batteryCelsius: frame.flatMap { $0.eligible($0.battery) }.map(aggregation.celsius)
        )
    }
}

/// 智能调速曲线的温度来源。
enum FanCurveSensor: String, Codable, CaseIterable, Identifiable, Sendable {
    case maxChip
    case cpu
    case gpu
    case ssd
    case battery

    var id: String { rawValue }

    /// 曲线编辑器可选的来源：只列出现在有读数的；已选中的来源始终保留，
    /// 它没有读数时界面可以用 `hasReading(in:)` 标成「无读数」。
    static func selectable(reading: FanTemperatureReading?, current: FanCurveSensor) -> [FanCurveSensor] {
        allCases.filter { sensor in
            if sensor == current { return true }
            guard let reading else { return sensor != .battery && sensor != .ssd }
            return sensor.hasReading(in: reading)
        }
    }

    /// 这个来源在这份读数里有没有温度。
    func hasReading(in reading: FanTemperatureReading) -> Bool {
        temperature(in: reading) != nil
    }

    var title: String {
        switch self {
        case .maxChip: FanitoLocalization.string("Higher of CPU and GPU")
        case .cpu: FanitoLocalization.string("CPU only")
        case .gpu: FanitoLocalization.string("GPU only")
        case .ssd: FanitoLocalization.string("SSD")
        case .battery: FanitoLocalization.string("Battery")
        }
    }

    /// 该来源当前的温度；读不到就是 nil，不用别的来源顶替。
    func temperature(in reading: FanTemperatureReading) -> Double? {
        switch self {
        case .maxChip: [reading.cpuCelsius, reading.gpuCelsius].compactMap { $0 }.max()
        case .cpu: reading.cpuCelsius
        case .gpu: reading.gpuCelsius
        case .ssd: reading.ssdCelsius
        case .battery: reading.batteryCelsius
        }
    }
}

/// 曲线上的一个控制点：温度 → 转速百分比。
struct FanCurvePoint: Codable, Equatable, Identifiable, Sendable {
    var id: UUID
    /// 温度，摄氏度。
    var celsius: Double
    /// 转速百分比 0…100：0 是风扇最低转速，100 是最高转速。
    var percent: Double

    init(id: UUID = UUID(), celsius: Double, percent: Double) {
        self.id = id
        self.celsius = celsius
        self.percent = percent
    }
}

/// 可编辑的调速曲线，点之间用单调三次样条插值。
struct FanCurveProfile: Codable, Equatable, Sendable {
    static let minimumPercent = 0.0
    static let maximumPercent = 100.0
    static let minimumPointCount = 2
    static let maximumPointCount = 8
    static let minimumCelsius = 30.0
    static let maximumCelsius = 100.0

    var sensor: FanCurveSensor
    var points: [FanCurvePoint]
    var aggregation: FanAggregation

    init(sensor: FanCurveSensor, points: [FanCurvePoint], aggregation: FanAggregation = .hottest) {
        self.sensor = sensor
        self.points = points
        self.aggregation = aggregation
    }

    /// 选择值时同时取走这个来源的原始时戳，不能用最新热帧给旧 SSD 样本续期。
    func observation(in frame: ThermalFrame) -> FanCurveObservation? {
        let reading: TemperatureReading? = switch sensor {
        case .cpu: frame.eligible(frame.cpu)
        case .gpu: frame.eligible(frame.gpu)
        case .maxChip: frame.hotterChip(aggregation)
        case .battery: frame.eligible(frame.battery)
        case .ssd: frame.internalSSD
        }
        guard let reading else { return nil }
        let hot = (frame.hotterChip(.hottest)?.maximum ?? 0) >= 90 || (frame.pressure ?? .nominal) >= .moderate
        return FanCurveObservation(
            celsius: aggregation.celsius(reading), stamp: reading.stamp, source: reading.source,
            isEstimated: reading.quality == .estimated, deviceID: sensor == .ssd ? reading.deviceID : nil,
            overheating: hot
        )
    }

    /// 曲线上的最高转速百分比。
    var peakPercent: Double {
        points.map(\.percent).max() ?? 0
    }

    /// 第一个控制点的温度，即「几度起转」。
    var startCelsius: Double? {
        points.first?.celsius
    }

    /// 在 `id` 之后插入一个控制点，保持温度从低到高：后面还有点就取中点，
    /// 否则在最后一点上方 5°。点不存在、已满或没有空位时返回 nil。
    func insertingPoint(after id: UUID) -> FanCurveProfile? {
        guard points.count < Self.maximumPointCount,
              let index = points.firstIndex(where: { $0.id == id }) else {
            return nil
        }

        let current = points[index]
        let celsius: Double
        let percent: Double
        if let following = points.dropFirst(index + 1).first {
            guard following.celsius - current.celsius > 1 else { return nil }
            celsius = ((current.celsius + following.celsius) / 2).rounded()
            // 取整：拖点和输入框都是整数百分比，免得显示 8% 实际按 7.5% 跑
            percent = ((current.percent + following.percent) / 2).rounded()
        } else {
            guard current.celsius < Self.maximumCelsius else { return nil }
            celsius = min(current.celsius + 5, Self.maximumCelsius)
            percent = current.percent
        }

        var next = self
        next.points.insert(FanCurvePoint(celsius: celsius, percent: percent), at: index + 1)
        return next
    }

    /// 在某个温度加一个点；不给转速就取曲线在这里的值，加完曲线形状不变。
    /// 已满、温度越界或和已有的点同温时返回 nil。
    func insertingPoint(atCelsius celsius: Double, percent: Double? = nil) -> FanCurveProfile? {
        let celsius = celsius.rounded()
        guard points.count < Self.maximumPointCount,
              (Self.minimumCelsius...Self.maximumCelsius).contains(celsius),
              !points.contains(where: { $0.celsius.rounded() == celsius }) else {
            return nil
        }
        var next = self
        let index = points.firstIndex { $0.celsius > celsius } ?? points.count
        // 取整：拖点和输入框都是整数百分比
        let value = min(max(percent ?? self.percent(at: celsius), Self.minimumPercent), Self.maximumPercent)
        next.points.insert(FanCurvePoint(celsius: celsius, percent: value.rounded()), at: index)
        return next
    }

    /// 删掉一个控制点；点不存在或已到最少点数时返回 nil。
    func removingPoint(_ id: UUID) -> FanCurveProfile? {
        guard points.count > Self.minimumPointCount,
              let index = points.firstIndex(where: { $0.id == id }) else {
            return nil
        }
        var next = self
        next.points.remove(at: index)
        return next
    }

    /// 某个温度对应的转速百分比（0…100）。
    func percent(at celsius: Double) -> Double {
        TemperatureFanCurve(points: points).percent(at: celsius)
    }

    /// 把温度、百分比夹到允许范围，按温度排序，保证点数在 2…8 且温度严格递增。
    func sanitized() -> FanCurveProfile {
        var cleaned = points
            .map { point in
                FanCurvePoint(
                    id: point.id,
                    celsius: min(max(point.celsius.rounded(), Self.minimumCelsius), Self.maximumCelsius),
                    percent: min(max(point.percent, Self.minimumPercent), Self.maximumPercent)
                )
            }
            .sorted { $0.celsius < $1.celsius }

        if cleaned.isEmpty {
            cleaned = BuiltInCoolingPreset.balanced.factoryCurve.points
        }

        while cleaned.count < Self.minimumPointCount {
            let last = cleaned[cleaned.count - 1]
            cleaned.append(
                FanCurvePoint(
                    celsius: min(last.celsius + 5, Self.maximumCelsius),
                    percent: min(last.percent + 10, Self.maximumPercent)
                )
            )
        }
        if cleaned.count > Self.maximumPointCount {
            cleaned = Array(cleaned.prefix(Self.maximumPointCount))
        }

        for index in cleaned.indices.dropFirst() where cleaned[index].celsius <= cleaned[index - 1].celsius {
            cleaned[index].celsius = min(cleaned[index - 1].celsius + 1, Self.maximumCelsius)
        }
        for index in cleaned.indices.dropLast().reversed() where cleaned[index].celsius >= cleaned[index + 1].celsius {
            cleaned[index].celsius = max(cleaned[index + 1].celsius - 1, Self.minimumCelsius)
        }

        return FanCurveProfile(sensor: sensor, points: cleaned, aggregation: aggregation)
    }

    /// 控制点的 UUID 每次生成都不同，比较曲线形状时只看温度和百分比。
    func hasSameShape(as other: FanCurveProfile) -> Bool {
        guard sensor == other.sensor, aggregation == other.aggregation, points.count == other.points.count else { return false }
        return zip(points, other.points).allSatisfy {
            $0.celsius == $1.celsius && $0.percent == $1.percent
        }
    }
}

/// 单调三次样条：温度 → 转速百分比。
struct TemperatureFanCurve {
    private let points: [FanCurvePoint]
    private let slopes: [Double]

    init(points: [FanCurvePoint]) {
        self.points = points
        slopes = Self.monotoneSlopes(points)
    }

    func percent(at celsius: Double) -> Double {
        guard let first = points.first, let last = points.last else { return FanCurveProfile.maximumPercent }
        if points.count == 1 { return first.percent }
        if celsius <= first.celsius { return first.percent }
        if celsius >= last.celsius { return last.percent }

        for index in 0..<(points.count - 1) {
            let x0 = points[index].celsius
            let x1 = points[index + 1].celsius
            if celsius > x1 { continue }

            let h = x1 - x0
            guard h > 0 else { return points[index + 1].percent }
            let t = (celsius - x0) / h
            let t2 = t * t
            let t3 = t2 * t
            let h00 = 2 * t3 - 3 * t2 + 1
            let h10 = t3 - 2 * t2 + t
            let h01 = -2 * t3 + 3 * t2
            let h11 = t3 - t2
            let value = h00 * points[index].percent
                + h10 * h * slopes[index]
                + h01 * points[index + 1].percent
                + h11 * h * slopes[index + 1]
            return min(max(value, FanCurveProfile.minimumPercent), FanCurveProfile.maximumPercent)
        }
        return last.percent
    }

    private static func monotoneSlopes(_ points: [FanCurvePoint]) -> [Double] {
        let n = points.count
        guard n >= 2 else { return Array(repeating: 0, count: max(n, 0)) }

        var delta = [Double](repeating: 0, count: n - 1)
        for i in 0..<(n - 1) {
            let h = points[i + 1].celsius - points[i].celsius
            delta[i] = h > 0 ? (points[i + 1].percent - points[i].percent) / h : 0
        }

        var m = [Double](repeating: 0, count: n)
        m[0] = delta[0]
        m[n - 1] = delta[n - 2]
        if n > 2 {
            for i in 1..<(n - 1) {
                if delta[i - 1] == 0 || delta[i] == 0 || delta[i - 1].sign != delta[i].sign {
                    m[i] = 0
                } else {
                    m[i] = (delta[i - 1] + delta[i]) / 2
                }
            }
        }

        for i in 0..<(n - 1) {
            if abs(delta[i]) < 1e-12 {
                m[i] = 0
                m[i + 1] = 0
                continue
            }
            let a = m[i] / delta[i]
            let b = m[i + 1] / delta[i]
            let s = a * a + b * b
            if s > 9 {
                let t = 3 / sqrt(s)
                m[i] = t * a * delta[i]
                m[i + 1] = t * b * delta[i]
            }
        }
        return m
    }
}

/// 百分比与转速互转：0% = 风扇最低转速，100% = 最高转速。
enum FanRPMScale {
    static func rpm(forPercent percent: Double, minimumRPM: Double, maximumRPM: Double) -> Double {
        let clamped = min(max(percent, 0), 100)
        return minimumRPM + (maximumRPM - minimumRPM) * clamped / 100
    }

    /// 最高转速不高于最低转速时返回 0。
    static func percent(forRPM rpm: Double, minimumRPM: Double, maximumRPM: Double) -> Double {
        guard maximumRPM > minimumRPM else { return 0 }
        return min(max((rpm - minimumRPM) / (maximumRPM - minimumRPM) * 100, 0), 100)
    }
}
