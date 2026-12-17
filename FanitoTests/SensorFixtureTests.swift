import XCTest
@testable import Fanito

@MainActor
final class SensorFixtureTests: XCTestCase {
    func testExportRetainsKeyInventoryButNoOpaqueBytesOrPeripheralIdentity() throws {
        let result = SMCSensorReader.Enumeration(total: 7, keys: [
            .init(name: "OSK0", type: "ch8*", bytes: [11, 22, 33], value: nil),
            .init(name: "SSN ", type: "ui32", bytes: [12, 34, 56, 78], value: 0),
            .init(name: "Tbad", type: "ch8*", bytes: [99], value: nil),
            .init(name: "Tstr", type: "flt ", bytes: Array(repeating: 42, count: 32), value: nil),
            .init(name: "Tp01", type: "flt ", bytes: [0, 0, 12, 66], value: 35),
            .init(name: "F0Ac", type: "fpe2", bytes: [33, 153], value: 2150.25),
            .init(name: "PSTR", type: "ioft", bytes: [0, 0, 4, 0, 0, 0, 0, 0], value: 4)
        ])
        let fixture = try SensorFixture(
            model: "Mac15,9", chip: "Apple M3 Max", osVersion: "27.0", smc: result,
            hid: [
                ["name": "pACC MTR Temp Sensor0", "celsius": 55],
                ["name": "PMU tdie0 Secret", "celsius": Double.nan],
                ["name": "Private USB", "location": "User", "celsius": 40],
                ["name": "NAND CH0 temp", "celsius": 45]
            ]
        )
        let json = try JSONEncoder().encode(fixture)
        let body = String(decoding: json, as: UTF8.self)
        for identity in ["Secret", "User", "Private USB"] { XCTAssertFalse(body.contains(identity)) }
        let copy = try JSONDecoder().decode(SensorFixture.self, from: json)
        XCTAssertEqual(copy.keys.map(\.name), result.keys.map(\.name))
        XCTAssertEqual(copy.keys.map(\.type), result.keys.map(\.type))
        XCTAssertTrue(copy.keys.prefix(4).allSatisfy { $0.bytes == nil })
        XCTAssertEqual(copy.keys.suffix(3).compactMap(\.bytes), result.keys.suffix(3).map(\.bytes))
        XCTAssertEqual(copy.hid.map(\.celsius), [55, nil, 40, 45])
        XCTAssertEqual(copy.hid.map(\.name), ["pACC MTR Temp Sensor0", nil, nil, "NAND CH0 temp"])
        XCTAssertFalse(SensorFixture.permitsRawValue("OSK0", "ui32"))
        XCTAssertFalse(SensorFixture.permitsRawValue("F0ID", "ui32"))
        XCTAssertTrue(SensorFixture.permitsRawValue("FS! ", "ui16"))
    }

    func testIncompleteSMCEnumerationCannotBePublishedAsEvidence() {
        let interrupted = SMCSensorReader.Enumeration(total: 12, keys: [], interruptedAt: 0)
        for result in [nil, interrupted, .init(total: 1, keys: [])] {
            XCTAssertThrowsError(try SensorFixture(
                model: "Mac15,9", chip: "Apple M3 Max", osVersion: "27.0", smc: result, hid: []
            ))
        }
    }

    func testRecordedSensorsDecodeAndDriveTheFactoryCurve() throws {
        let directory = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures")
        let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "json" }
        XCTAssertTrue(files.contains { $0.lastPathComponent == "Mac15,9.json" })
        for file in files {
            let fixture = try JSONDecoder().decode(SensorFixture.self, from: Data(contentsOf: file))
            XCTAssertEqual(fixture.version, 1)
            XCTAssertEqual(fixture.keys.count, fixture.total)
            for key in fixture.keys where key.bytes != nil {
                XCTAssertTrue(SensorFixture.permitsRawValue(key.name, key.type), key.name)
            }
            let decision = fixture.replay()
            XCTAssertEqual(decision, fixture.baseline, file.lastPathComponent)
            if file.lastPathComponent == "Mac15,9.json" {
                XCTAssertEqual(fixture.model, "Mac15,9")
                XCTAssertEqual(fixture.chip, "Apple M3 Max")
                XCTAssertEqual(decision.cpuSource, "SMC M3 table")
                XCTAssertEqual(decision.gpuSource, "SMC M3 table")
                XCTAssertEqual(decision.targets.keys.sorted(), [0, 1])
                XCTAssertGreaterThan(try XCTUnwrap(decision.temperature), 10)
                XCTAssertTrue(decision.targets.values.allSatisfy { $0.isFinite && $0 > 0 })
            }
        }
    }
}
