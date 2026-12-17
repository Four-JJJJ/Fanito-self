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

    func testUnknownVariantsNeverInheritControlKeysBySubstring() {
        for brand in ["Apple M5 Extreme", "Apple M5 Pro Max", "Other A18 Pro", "Apple M7",
                      "Apple Silicon", "Intel(R) Core(TM) i7-8700 CPU @ 3.20GHz"] {
            XCTAssertNil(keys(brand), brand)
        }
    }

    func testEmbeddedProfilesCoverChipVariantsWithoutBorrowingEvidence() throws {
        let tables = SensorTables.current
        for generation in 1...6 {
            for suffix in ["", " Pro", " Max", " Ultra"] {
                let brand = "Apple M\(generation)\(suffix)"
                let p = try XCTUnwrap(tables.profile(brand: brand, model: "Unverified"), brand)
                XCTAssertFalse(p.cpuKeys.isEmpty)
                XCTAssertFalse(p.gpuKeys.isEmpty)
                XCTAssertTrue(Set(p.cpuKeys).isDisjoint(with: p.gpuKeys))
                XCTAssertTrue(p.hotspotKeys.isEmpty)
                XCTAssertNil(p.fixture)
            }
        }
        XCTAssertNotEqual(keys("Apple M4")?.gpu, keys("Apple M4 Pro")?.gpu)
        XCTAssertNotEqual(keys("Apple M5")?.cpu, keys("Apple M5 Pro")?.cpu)
        XCTAssertEqual(keys("Apple M5 Max")?.cpu, keys("Apple M5 Pro")?.cpu)
        XCTAssertNotNil(keys("Apple A18 Pro"))
        let intel = try XCTUnwrap(tables.profile(brand: "Intel(R) Core(TM) i7", model: "Mac"))
        XCTAssertFalse(intel.packageKeys.isEmpty)
        XCTAssertFalse(intel.ssdKeys.isEmpty)
        XCTAssertTrue(intel.acceptsTemperature(type: "sp78", length: 2))
        XCTAssertFalse(intel.acceptsTemperature(type: "sp78", length: 4))
    }

    func testHotspotsRequireMatchingModelChipAndOS() throws {
        let tables = SensorTables.current
        let p = try XCTUnwrap(tables.profile(brand: "Apple M3 Max", model: "Mac15,9", osMajor: 27))
        XCTAssertEqual(p.fixture, "Mac15,9.json")
        XCTAssertFalse(p.hotspotKeys.isEmpty)
        XCTAssertTrue(Set(p.hotspotKeys).isSubset(of: p.cpuKeys + p.gpuKeys))
        XCTAssertTrue(p.acceptsTemperature(type: "flt ", length: 4))
        XCTAssertTrue(p.acceptsTemperature(type: "0x666C7400", length: 4))
        XCTAssertFalse(p.acceptsTemperature(type: "ui32", length: 4))
        XCTAssertFalse(p.acceptsTemperature(type: "flt ", length: 3))
        XCTAssertEqual(tables.profile(brand: "Apple M3 Pro", model: "Mac15,9", osMajor: 27)?.hotspotKeys, [])
        XCTAssertEqual(tables.profile(brand: "Apple M3 Max", model: "Mac15,9", osMajor: 26)?.hotspotKeys, [])
        XCTAssertNil(tables.profile(brand: "Apple M3 Max", model: "Mac15,9", osMajor: 14))
    }

    @MainActor
    func testEveryHotspotIsBackedByAValidReadingInItsFixture() throws {
        let profile = try XCTUnwrap(SensorTables.current.profile(brand: "Apple M3 Max", model: "Mac15,9", osMajor: 27))
        let directory = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures")
        let url = directory.appendingPathComponent(try XCTUnwrap(profile.fixture))
        let fixture = try JSONDecoder().decode(SensorFixture.self, from: Data(contentsOf: url))
        let candidates = Set(profile.cpuKeys + profile.gpuKeys)
        let observed = fixture.keys.compactMap { key -> String? in
            guard candidates.contains(key.name), let bytes = key.bytes,
                  profile.acceptsTemperature(type: key.type, length: bytes.count),
                  let reading = SMCSensorReader.decode(bytes: bytes, type: key.type),
                  SensorLimits.temperature.contains(reading) else { return nil }
            return key.name
        }
        XCTAssertFalse(observed.isEmpty)
        XCTAssertEqual(Set(profile.hotspotKeys), Set(observed))
    }

    func testFanFormatsRequireMatchingKeyAndWidth() {
        let tables = SensorTables.current
        XCTAssertTrue(tables.acceptsFan(key: "F0Tg", type: "flt ", length: 4))
        XCTAssertTrue(tables.acceptsFan(key: "F1Mn", type: "fpe2", length: 2))
        XCTAssertTrue(tables.acceptsFan(key: "F7md", type: "ui8\0", length: 1))
        XCTAssertTrue(tables.acceptsFan(key: "F0Md", type: "0x75693800", length: 1))
        XCTAssertTrue(tables.acceptsFan(key: "F7Md", type: "ui8 ", length: 1))
        XCTAssertTrue(tables.acceptsFan(key: "FS! ", type: "ui16", length: 2))
        XCTAssertFalse(tables.acceptsFan(key: "F0Tg", type: "ui32", length: 4))
        XCTAssertFalse(tables.acceptsFan(key: "F0Ac", type: "flt ", length: 2))
        XCTAssertFalse(tables.acceptsFan(key: "F0Md", type: "flag", length: 1))
        XCTAssertFalse(tables.acceptsFan(key: "F0ZZ", type: "flt ", length: 4))
        XCTAssertFalse(tables.acceptsFan(key: "F#Md", type: "ui8 ", length: 1))
        XCTAssertFalse(tables.acceptsFan(key: "F8Md", type: "ui8 ", length: 1))
    }

    func testUnknownChipUsesEstimatedCPUAndDisplayOnlyGPU() {
        let stamp = SampleStamp(epoch: 1, sampleID: 7, capturedAt: 22)
        let discovered = AppleChipSensors.unknownGPUKeys(["Tp00", "TG0H", "Tg0a", "Tg", "Tg01", "Tg01"])
        XCTAssertEqual(discovered, ["Tg0a", "Tg01"])
        let gpu = discovered.map { TemperatureSensor(name: $0, valueCelsius: 66) }
        let pair = AppleChipSensors.unknownReadings(tdie: [51, 55, .nan], gpu: gpu, stamp: stamp)
        XCTAssertEqual(pair.cpu?.count, 2)
        XCTAssertEqual(pair.cpu?.value, 53)
        XCTAssertEqual(pair.cpu?.maximum, 55)
        XCTAssertEqual(pair.cpu?.quality, .estimated)
        XCTAssertEqual(pair.gpu?.quality, .displayOnly)
        XCTAssertEqual(pair.cpu?.stamp, stamp)
        XCTAssertEqual(pair.gpu?.stamp, stamp)
        XCTAssertEqual(pair.gpu?.count, 2)
        XCTAssertEqual(pair.cpu?.source, "PMU tdie")
        XCTAssertTrue(pair.gpu?.source.contains("Tg") == true)
        let missing = AppleChipSensors.unknownReadings(tdie: [.nan], gpu: [], stamp: stamp)
        XCTAssertNil(missing.cpu)
        XCTAssertNil(missing.gpu)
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
