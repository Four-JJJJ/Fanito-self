import XCTest
@testable import Fanito

@MainActor
final class FanCurveSourceTests: XCTestCase {
    private let now = SampleStamp(epoch: 2, sampleID: 7, capturedAt: 100)
    private let earlier = SampleStamp(epoch: 2, sampleID: 6, capturedAt: 97)

    private func reading(
        _ values: [Double], stamp: SampleStamp, quality: ReadingQuality = .measured, deviceID: UInt64? = nil
    ) -> TemperatureReading? {
        TemperatureReading(
            source: "fixture",
            sensors: values.enumerated().map { TemperatureSensor(name: "sensor \($0.offset)", valueCelsius: $0.element) },
            stamp: stamp, quality: quality, deviceID: deviceID
        )
    }

    func testAggregationUsesSelectedSourcesOwnAgeAndProtectionAlwaysSeesHotspot() throws {
        let frame = ThermalFrame(
            stamp: now, cpu: reading([40, 94], stamp: earlier),
            gpu: reading([70, 74], stamp: now), pressure: .nominal
        )
        var curve = BuiltInCoolingPreset.balanced.factoryCurve
        let hot = try XCTUnwrap(curve.observation(in: frame))
        XCTAssertEqual(hot.celsius, 94)
        XCTAssertEqual(hot.stamp, earlier)
        curve.aggregation = .average
        let mean = try XCTUnwrap(curve.observation(in: frame))
        XCTAssertEqual(mean.celsius, 72)
        XCTAssertEqual(mean.stamp, now)
        XCTAssertTrue(mean.overheating)
        XCTAssertFalse(curve.hasSameShape(as: BuiltInCoolingPreset.balanced.factoryCurve))
        XCTAssertEqual(curve.sanitized().aggregation, .average)
        var snapshot = SystemSnapshot()
        snapshot.thermalFrame = frame
        XCTAssertEqual(FanTemperatureReading(snapshot: snapshot, aggregation: .average).cpuCelsius, 67)
        XCTAssertEqual(FanTemperatureReading(snapshot: snapshot).cpuCelsius, 94)
    }

    func testOnlyEligibleMeasurementsFromCurrentEpochEnterControl() throws {
        let beforeSleep = SampleStamp(epoch: 1, sampleID: 42, capturedAt: 99)
        let curve = BuiltInCoolingPreset.strong.factoryCurve
        let mixed = ThermalFrame(
            stamp: now, cpu: reading([62], stamp: now, quality: .estimated),
            gpu: reading([99], stamp: now, quality: .displayOnly), pressure: .moderate
        )
        let observation = try XCTUnwrap(curve.observation(in: mixed))
        XCTAssertEqual(observation.celsius, 62)
        XCTAssertTrue(observation.isEstimated)
        XCTAssertEqual(observation.source, "fixture")
        XCTAssertTrue(observation.overheating)
        let stale = ThermalFrame(
            stamp: now, cpu: reading([85], stamp: now, quality: .stale),
            gpu: reading([62], stamp: beforeSleep)
        )
        XCTAssertNil(curve.observation(in: stale))
    }

    func testInternalSSDIdentityRequiresExplicitReconfirmationOnReplacement() throws {
        var curve = BuiltInCoolingPreset.strong.factoryCurve
        curve.sensor = .ssd
        func disk(_ id: UInt64?, quality: ReadingQuality = .measured) -> ThermalFrame {
            ThermalFrame(stamp: now, ssd: self.reading([49], stamp: earlier, quality: quality, deviceID: id))
        }
        XCTAssertNil(curve.observation(in: disk(nil)))
        XCTAssertNil(curve.observation(in: disk(1, quality: .displayOnly)))
        XCTAssertNil(curve.observation(in: disk(1, quality: .stale)))
        let first = try XCTUnwrap(curve.observation(in: disk(1)))
        let second = try XCTUnwrap(curve.observation(in: disk(2)))
        XCTAssertEqual(first.stamp, earlier)
        var binding = SSDControlBinding()
        XCTAssertTrue(binding.accepts(first, explicit: false))
        XCTAssertFalse(binding.accepts(second, explicit: false))
        XCTAssertTrue(binding.accepts(first, explicit: false))
        XCTAssertTrue(binding.accepts(second, explicit: true))
        XCTAssertFalse(binding.accepts(first, explicit: false))
        var snapshot = SystemSnapshot()
        snapshot.thermalFrame = disk(2)
        let reading = FanTemperatureReading(snapshot: snapshot)
        XCTAssertEqual(reading.ssdCelsius, 49)
        XCTAssertTrue(FanCurveSensor.selectable(reading: reading, current: .cpu).contains(.ssd))
    }

    func testAsymmetricRampUsesElapsedSecondsCapsPausesAndEscapesHeat() {
        let profile = BuiltInCoolingPreset.strong.factoryCurve
        func step(_ elapsed: Double, temperature: Double = 95, overheating: Bool = false) -> Double {
            FanCurveControlTarget.percent(profile: profile, temperature: temperature, previous: 50,
                                          force: false, elapsed: elapsed, overheating: overheating)
        }
        XCTAssertEqual(step(0), 50)
        XCTAssertEqual(step(0.3), 53)
        XCTAssertEqual(step(1.5), 65)
        XCTAssertEqual(step(2), 70)
        XCTAssertEqual(step(45), 70)
        XCTAssertEqual(step(0.3, overheating: true), 100)
        XCTAssertTrue(FanCurveControlTarget.shouldApply(target: 51, previous: 50, profile: profile, force: false, overheating: true))
        XCTAssertFalse(FanCurveControlTarget.shouldApply(target: 49, previous: 50, profile: profile, force: false, overheating: true))
        XCTAssertEqual(step(1, temperature: 30), 47.5)
        XCTAssertEqual(step(5, temperature: 30), 45)
        XCTAssertEqual(step(2, temperature: 30, overheating: true), 45)
    }
}
