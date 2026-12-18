import os
import XCTest

final class SensorFixtureHelperTests: XCTestCase {
    private struct Recording: Decodable {
        struct Key: Decodable {
            let name: String
            let type: String
            let bytes: [UInt8]?
        }

        struct Decision: Decodable {
            let targets: [Int: Float]
        }

        let chip: String
        let model: String
        let osVersion: String
        let keys: [Key]
        let baseline: Decision
    }

    func testRecordedCurveBatchPassesProtectionAndReturnsReadback() throws {
        let directory = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("FanitoTests/Fixtures")
        let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "json" }
        XCTAssertFalse(files.isEmpty)
        for file in files {
            let record = try JSONDecoder().decode(Recording.self, from: Data(contentsOf: file))
            let targets = record.baseline.targets
            if targets.isEmpty {
                XCTAssertNotEqual(record.model, "Mac15,9")
                continue
            }
            let clock = VirtualClock()
            let smc = FakeSMC.appleSilicon(fans: [], clock: clock, forceTest: false)
            for key in record.keys {
                guard let bytes = key.bytes, !bytes.isEmpty else { continue }
                var type = key.type
                if type.hasPrefix("0x"), let raw = UInt32(type.dropFirst(2), radix: 16) {
                    type = withUnsafeBytes(of: raw.bigEndian) { String(decoding: $0, as: UTF8.self) }
                }
                guard bytes.count <= 32, type.utf8.count == 4 else { return XCTFail(key.name) }
                smc.setKey(key.name, bytes, type: type)
            }
            let os = try XCTUnwrap(record.osVersion.split(separator: ".").first.flatMap { Int($0) })
            let profile = SensorTables.current.profile(brand: record.chip, model: record.model, osMajor: os)
            let pressure = OSAllocatedUnfairLock(initialState: 0)
            let time = OSAllocatedUnfairLock<TimeInterval>(initialState: 100)
            let protection = FanProtection(
                pressure: { pressure.withLock { $0 } }, hotspotKeys: profile?.hotspotKeys ?? [],
                hotspotLimit: profile?.hotspotLimit ?? .infinity,
                startupGrace: profile?.startupGrace ?? SensorTables.current.startupGrace, profile: profile
            )
            let service = FanitoHelperService(
                powerReady: true, protection: protection,
                makeDriver: { FanHardwareDriver(store: smc, clock: clock.driverClock, abort: $0) },
                launchBuild: "42", now: { time.withLock { $0 } }
            )
            let session = service.makeSession(uid: 501)
            XCTAssertEqual(try Peer.call(ControlRequest(version: 1), session.hello).rejection, .incompatible)
            let hello = try Peer.call(ControlRequest(), session.hello)
            func batch(_ sequence: UInt64, epoch: UInt64 = 1, explicit: Bool = false) -> ControlRequest {
                let capturedAt = time.withLock { now in
                    now += 2
                    return now
                }
                return ControlRequest(lease: hello.lease, generation: hello.generation, sequence: sequence,
                    sample: SampleStamp(epoch: epoch, sampleID: sequence, capturedAt: capturedAt),
                    targets: targets, explicit: explicit)
            }
            let request = batch(1, explicit: true)
            let receipt = try Peer.call(request, session.acquire)
            XCTAssertEqual(receipt.requestID, request.requestID)
            XCTAssertEqual(receipt.phase, .controlled)
            XCTAssertFalse(receipt.rollbackFailed)
            // 浮点风扇按整转写入，和请求最多差半转
            for (index, rpm) in targets {
                XCTAssertEqual(receipt.modes[index], 1)
                XCTAssertEqual(try XCTUnwrap(receipt.targets[index]), rpm, accuracy: 0.5)
                XCTAssertEqual(smc.float("F\(index)Tg"), rpm, accuracy: 0.5)
            }
            let release = ControlRequest(lease: hello.lease, generation: hello.generation, sequence: 2)
            XCTAssertEqual(try Peer.call(release, session.release).phase, .released)
            XCTAssertEqual(try Peer.call(batch(3), session.acquire).phase, .controlled)
            service.prepareForSleep()
            XCTAssertEqual(service.phase, .released)
            XCTAssertEqual(try Peer.call(batch(4), session.acquire).rejection, .sleeping)
            service.systemDidWake()
            XCTAssertEqual(try Peer.call(batch(5, epoch: 2), session.acquire).phase, .controlled)
            pressure.withLock { $0 = 2 }
            service.poll()
            service.waitForHardware()
            XCTAssertEqual(service.phase, .released)
            pressure.withLock { $0 = 0 }
            XCTAssertEqual(try Peer.call(batch(6, epoch: 2), session.acquire).rejection, .protectionTriggered)
            XCTAssertEqual(try Peer.call(batch(7, epoch: 2, explicit: true), session.acquire).phase, .controlled)
            service.clientDidDisconnect(session.lease)
            service.waitForHardware()
            XCTAssertEqual(service.phase, .released)
        }
    }
}
