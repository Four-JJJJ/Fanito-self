import XCTest
@testable import Fanito

final class ChipSensorTests: XCTestCase {
    private func keys(_ brand: String) -> (cpu: [String], gpu: [String])? {
        AppleChipSensors.smcKeys(brand: brand)
    }

    func testGenerationParsingIsStrict() {
        XCTAssertEqual(AppleChipSensors.generation(brand: "Apple M1"), 1)
        XCTAssertEqual(AppleChipSensors.generation(brand: "Apple M2 Pro"), 2)
        XCTAssertEqual(AppleChipSensors.generation(brand: "Apple M10"), 10)
        XCTAssertNil(AppleChipSensors.generation(brand: "Apple M1x"))
        XCTAssertNil(AppleChipSensors.generation(brand: "Apple A18 Pro"))
        XCTAssertNil(AppleChipSensors.generation(brand: "Intel(R) Core(TM) i9-9980HK CPU @ 2.40GHz"))
    }

    func testKeyTablesPerGeneration() {
        XCTAssertEqual(keys("Apple M1")?.cpu.first, "Tp09")
        XCTAssertEqual(keys("Apple M1")?.gpu, ["Tg05", "Tg0D", "Tg0L", "Tg0T"])
        XCTAssertEqual(keys("Apple M2 Pro")?.gpu, ["Tg0f", "Tg0j"])
        XCTAssertEqual(keys("Apple M3 Max")?.cpu.first, "Te05")
        XCTAssertEqual(keys("Apple M3 Max")?.gpu.first, "Tf14")
        XCTAssertEqual(keys("Apple A18 Pro")?.cpu, ["Te05", "Te0S", "Tp05", "Tp0D"])
    }

    func testM4BaseAndProGPUKeysAreNotMixed() throws {
        let base = try XCTUnwrap(keys("Apple M4")).gpu
        let pro = try XCTUnwrap(keys("Apple M4 Pro")).gpu
        XCTAssertTrue(base.contains("Tg0G") && base.contains("Tg0H"))
        XCTAssertFalse(base.contains("Tg1U"))
        XCTAssertTrue(pro.contains("Tg1U") && pro.contains("Tg1k"))
        XCTAssertFalse(pro.contains("Tg0G"))
        XCTAssertEqual(keys("Apple M4 Max")?.gpu, pro)
    }

    func testM5BaseAndProMaxUltraCPUKeysAreNotMixed() {
        let baseCPU = ["Tp00", "Tp04", "Tp0C", "Tp0G", "Tp0X", "Tp0a", "Tp0y", "Tp12", "Tp16", "Tp1E"]
        let proCPU = ["Tp00", "Tp04", "Tp08", "Tp0C", "Tp0G", "Tp0K", "Tp0O", "Tp0R", "Tp0U",
                      "Tp0X", "Tp0a", "Tp0d", "Tp0g", "Tp0j", "Tp0m", "Tp0p", "Tp0u", "Tp0y"]
        let m5GPU = ["Tg0U", "Tg0X", "Tg0d", "Tg0g", "Tg0j", "Tg1Y", "Tg1c", "Tg1g"]
        XCTAssertEqual(keys("Apple M5")?.cpu, baseCPU)
        for brand in ["Apple M5 Pro", "Apple M5 Max", "Apple M5 Ultra"] {
            XCTAssertEqual(keys(brand)?.cpu, proCPU, brand)
        }
        for brand in ["Apple M5", "Apple M5 Pro", "Apple M5 Max"] {
            XCTAssertEqual(keys(brand)?.gpu, m5GPU, brand)
        }
    }

    func testM6KeyTablesArePinned() {
        let cpu = ["Tp0j", "Tp0g", "Tp09", "Tp07", "Tp0m", "Tp0L", "Tp0I", "Tp0d", "Tp0E",
                   "Tp0G", "Tp0b", "Tp05", "Te07", "Te08", "Te09", "Te0c", "Te0h", "Te0i"]
        let gpu = ["Tg1e", "Tg0d", "Tg0c", "Tg0b", "Tg1c", "Tg1d", "Tg07", "Tg1f", "Tg09", "Tg0a", "Tg1g", "Tg1h"]
        for brand in ["Apple M6", "Apple M6 Max"] {
            XCTAssertEqual(keys(brand)?.cpu, cpu, brand)
            XCTAssertEqual(keys(brand)?.gpu, gpu, brand)
        }
    }

    func testUnknownAndIntelHaveNoAppleKeys() {
        XCTAssertNil(keys("Apple M7"))
        XCTAssertNil(keys("Apple Silicon"))
        XCTAssertNil(keys("Intel(R) Core(TM) i7-8700 CPU @ 3.20GHz"))
    }

    func testCoreKindClassificationDependsOnGeneration() {
        let p = UInt8(ascii: "P"), m = UInt8(ascii: "M"), e = UInt8(ascii: "E")
        XCTAssertEqual(CPUCoreKind.classify(clusterType: p, generation: 3), .performance)
        XCTAssertEqual(CPUCoreKind.classify(clusterType: p, generation: 4), .performance)
        XCTAssertEqual(CPUCoreKind.classify(clusterType: p, generation: 5), .superCore)
        XCTAssertEqual(CPUCoreKind.classify(clusterType: p, generation: nil), .performance)
        XCTAssertEqual(CPUCoreKind.classify(clusterType: m, generation: 5), .performance)
        XCTAssertEqual(CPUCoreKind.classify(clusterType: e, generation: 3), .efficiency)
        XCTAssertEqual(CPUCoreKind.classify(clusterType: e, generation: 5), .efficiency)
        XCTAssertNil(CPUCoreKind.classify(clusterType: UInt8(ascii: "X"), generation: 5))
        XCTAssertTrue(CPUCoreKind.superCore < .performance && .performance < .efficiency)
    }
}
