import os
import XCTest
@testable import Fanito

@MainActor
final class SamplingSafetyTests: XCTestCase {
    func testInvalidTemperaturesCannotPoisonTheGroup() {
        let sensors = [Double.nan, .infinity, 9, 121, 45, 75].map { TemperatureSensor(name: "T", valueCelsius: $0) }
        let reading = TemperatureReading(source: "SMC", sensors: sensors)
        XCTAssertEqual(reading?.value, 60)
        XCTAssertEqual(reading?.sensors.count, 2)
        XCTAssertNil(TemperatureReading.single(source: "T", name: "T", value: .nan))
    }

    func testGPURejectsPercentagesOutsideTheSensorRange() {
        for invalid in [Double.nan, .infinity, -1, 101] {
            XCTAssertNil(SystemSampler.gpuUtilization(statistics: ["Device Utilization %": invalid], agcInfo: nil))
        }
    }
}

extension SamplingSafetyTests {
    func testMetricsDoNotCarryHostOrVolumeNames() {
        let volume = VolumeUsage(mountPath: "/", format: nil, totalBytes: 100, availableBytes: 80)
        XCTAssertEqual(volume.id, "/")
        XCTAssertFalse(Mirror(reflecting: HostDetails()).children.contains { $0.label == "name" })
        XCTAssertFalse(Mirror(reflecting: volume).children.contains { $0.label == "name" })
    }
}
