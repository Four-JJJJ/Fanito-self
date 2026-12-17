import XCTest
@testable import Fanito

@MainActor
final class FanCurveBehaviorTests: XCTestCase {
    // 这段直线每升高 1°C 增加 1 个百分点，方便区分温度滞后和步长限制。
    private let linear = FanCurveProfile(sensor: .cpu, points: [
        FanCurvePoint(celsius: 40, percent: 20),
        FanCurvePoint(celsius: 80, percent: 60),
    ])

    func testLargeChangesRampBothWaysExceptOnFirstOrForcedApplication() {
        func target(_ temperature: Double, from previous: Double?, force: Bool = false) -> Double {
            FanCurveControlTarget.percent(profile: linear, temperature: temperature, previous: previous, force: force)
        }
        XCTAssertEqual(target(90, from: 40), 60)
        XCTAssertEqual(target(30, from: 40), 35)
        XCTAssertEqual(target(90, from: nil), 60)
        XCTAssertEqual(target(40, from: 60, force: true), 20)
    }

    func testCoolingHysteresisHoldsSmallDropsWithoutDelayingHeating() {
        func target(_ temperature: Double) -> Double {
            FanCurveControlTarget.percent(profile: linear, temperature: temperature, previous: 40, force: false)
        }
        XCTAssertEqual(target(59), 40, accuracy: 1e-8)
        XCTAssertEqual(target(55), 37, accuracy: 1e-8)
        XCTAssertEqual(target(63), 43, accuracy: 1e-8)
    }

    func testSettledPercentFollowsStepsHysteresisAndDeadband() {
        func settled(_ temperature: Double, from previous: Double) -> Double {
            FanCurveControlTarget.settledPercent(profile: linear, temperature: temperature, from: previous)
        }
        XCTAssertEqual(settled(66, from: 40), 46, accuracy: 1e-8)
        // 降温：按 52° 查曲线是 32%，一步步降到 32% 停下
        XCTAssertEqual(settled(50, from: 60), 32, accuracy: 1e-8)
        XCTAssertEqual(settled(60, from: 40), 40, accuracy: 1e-8)
    }

    func testDeadbandSuppressesJitterButStillReachesCustomLimits() {
        func writes(_ target: Double, from previous: Double?, force: Bool = false) -> Bool {
            FanCurveControlTarget.shouldApply(target: target, previous: previous, profile: linear, force: force)
        }
        XCTAssertTrue(writes(40, from: nil))
        XCTAssertFalse(writes(41.9, from: 40))
        XCTAssertTrue(writes(38, from: 40))
        XCTAssertTrue(writes(42.0.nextDown, from: 40))
        XCTAssertTrue(writes(20, from: 21))
        XCTAssertTrue(writes(60, from: 59))
        XCTAssertFalse(writes(60, from: 60))
        XCTAssertTrue(writes(60, from: 60, force: true))
    }

    func testChipSelectionUsesOnlyAvailableChipReadings() {
        var reading = FanTemperatureReading(cpuCelsius: 52, gpuCelsius: 67, ssdCelsius: 75, batteryCelsius: 34)
        XCTAssertEqual(FanCurveSensor.maxChip.temperature(in: reading), 67)
        XCTAssertEqual(FanCurveSensor.cpu.temperature(in: reading), 52)
        XCTAssertEqual(FanCurveSensor.battery.temperature(in: reading), 34)
        reading.gpuCelsius = nil
        XCTAssertEqual(FanCurveSensor.maxChip.temperature(in: reading), 52)
        XCTAssertNil(FanCurveSensor.gpu.temperature(in: reading))
        reading.cpuCelsius = nil
        XCTAssertNil(FanCurveSensor.maxChip.temperature(in: reading))
    }

    func testStaleSSDIsUnavailableForControlButRemainsVisibleWhenSelected() {
        var sample = SystemSnapshot()
        sample.power.cpuTemperatureCelsius = 72
        sample.driveHealth = DriveHealth(temperatureCelsius: 49, temperatureIsStale: true)
        let stale = FanTemperatureReading(snapshot: sample)
        XCTAssertNil(FanCurveSensor.ssd.temperature(in: stale))
        XCTAssertFalse(FanCurveSensor.selectable(reading: stale, current: .cpu).contains(.ssd))
        XCTAssertTrue(FanCurveSensor.selectable(reading: stale, current: .ssd).contains(.ssd))

        for source in [nil, "NVMe SMART (external)", "NVMe SMART (internal)"] {
            sample.driveHealth = DriveHealth(temperatureCelsius: 53, temperatureSource: source)
            XCTAssertNil(FanTemperatureReading(snapshot: sample).ssdCelsius, "不能仅凭展示值确认内置盘身份")
        }
        XCTAssertNil(FanTemperatureReading(snapshot: sample).cpuCelsius, "展示缓存不能作为控制依据")
    }

    func testNewCurvesEncodeHotspotAndFactoryKnotsReflectHotterInput() throws {
        for curve in BuiltInCoolingPreset.allCases.map(\.factoryCurve) + [linear] {
            let json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(curve)) as? [String: Any])
            XCTAssertEqual(json["aggregation"] as? String, "hottest")
        }
        XCTAssertEqual(BuiltInCoolingPreset.quiet.factoryCurve.percent(at: 80), 35)
        XCTAssertEqual(BuiltInCoolingPreset.balanced.factoryCurve.percent(at: 75), 45)
        XCTAssertEqual(BuiltInCoolingPreset.strong.factoryCurve.percent(at: 70), 70)
    }

    func testInsertAndRemovePreserveNeighborsAndRoundTheDisplayedMidpoint() throws {
        let left = FanCurvePoint(celsius: 40, percent: 0)
        let right = FanCurvePoint(celsius: 55, percent: 15)
        let curve = FanCurveProfile(sensor: .gpu, points: [left, right])
        let edited = try XCTUnwrap(curve.insertingPoint(after: left.id))
        XCTAssertEqual(edited.points.map(\.celsius), [40, 48, 55])
        XCTAssertEqual(edited.points.map(\.percent), [0, 8, 15])
        XCTAssertEqual(edited.removingPoint(edited.points[1].id), curve)
        XCTAssertNil(curve.removingPoint(left.id))
    }

    func testInsertRespectsOneDegreeSpacingAndUpperBoundary() throws {
        let left = FanCurvePoint(celsius: 97, percent: 70)
        let right = FanCurvePoint(celsius: 98, percent: 75)
        let curve = FanCurveProfile(sensor: .cpu, points: [left, right])
        XCTAssertNil(curve.insertingPoint(after: left.id))
        let edited = try XCTUnwrap(curve.insertingPoint(after: right.id))
        let last = try XCTUnwrap(edited.points.last)
        XCTAssertEqual(last.celsius, 100)
        XCTAssertEqual(last.percent, 75)
        XCTAssertNil(edited.insertingPoint(after: last.id))
    }

    func testInsertingAtATemperatureKeepsTheCurveAndRejectsTakenOrFullSlots() throws {
        let edited = try XCTUnwrap(linear.insertingPoint(atCelsius: 59.6))
        XCTAssertEqual(edited.points.map(\.celsius), [40, 60, 80])
        XCTAssertEqual(edited.points.map(\.percent), [20, 40, 60])
        XCTAssertEqual(linear.insertingPoint(atCelsius: 30)?.points.first?.celsius, 30)
        XCTAssertNil(linear.insertingPoint(atCelsius: 40))
        XCTAssertNil(linear.insertingPoint(atCelsius: 101))
        let full = FanCurveProfile(sensor: .cpu, points: stride(from: 30.0, through: 100, by: 10).map {
            FanCurvePoint(celsius: $0, percent: $0 - 30)
        })
        XCTAssertNil(full.insertingPoint(atCelsius: 35))
    }

    func testDraggingAcrossANeighborPreservesIdentityAndAvoidsCollisions() {
        let moving = linear.points[0]
        let stationary = linear.points[1]
        let temperature = FanCurveEditing.freeCelsius(requested: 79.8, current: moving.celsius, occupied: [80])
        let moved = FanCurveEditing.replacing(moving.id, celsius: temperature, percent: 65, in: linear).sanitized()
        XCTAssertEqual(moved.points, [stationary, FanCurvePoint(id: moving.id, celsius: 81, percent: 65)])
        XCTAssertEqual(FanCurveEditing.celsiusRange(in: moved.points, at: 1), 81...100)
        XCTAssertEqual(FanCurveEditing.freeCelsius(requested: 80, current: 81, occupied: [80]), 79)
        XCTAssertEqual(FanCurveEditing.freeCelsius(requested: 101, current: 81, occupied: [99, 100]), 98)
    }

    func testInvalidSavedPointsStayWithinBoundsAndRemainEditable() {
        let curve = FanCurveProfile(sensor: .ssd, points: [
            FanCurvePoint(celsius: 101, percent: 120),
            FanCurvePoint(celsius: 22, percent: -10),
            FanCurvePoint(celsius: 99.9, percent: 75),
        ]).sanitized()
        XCTAssertEqual(curve.points.map(\.celsius), [30, 99, 100])
        XCTAssertEqual(Set(curve.points.map(\.percent)), [0, 75, 100])
        XCTAssertEqual(curve.sanitized(), curve)
    }

    func testRPMUsesEachFansRangeAndClampsStoppedOrOutOfRangeReadings() {
        XCTAssertEqual(FanController.rpm(forPercent: 25, minimumRPM: 1200, maximumRPM: 5000), 2150)
        XCTAssertEqual(FanRPMScale.rpm(forPercent: 25, minimumRPM: 1500, maximumRPM: 5500), 2500)
        XCTAssertEqual(FanController.percent(forRPM: 2150, minimumRPM: 1200, maximumRPM: 5000), 25)
        XCTAssertEqual(FanRPMScale.percent(forRPM: 0, minimumRPM: 1200, maximumRPM: 5000), 0)
        XCTAssertEqual(FanRPMScale.percent(forRPM: 5600, minimumRPM: 1200, maximumRPM: 5000), 100)
        XCTAssertEqual(FanRPMScale.percent(forRPM: 2000, minimumRPM: 1200, maximumRPM: 1200), 0)
    }
}
