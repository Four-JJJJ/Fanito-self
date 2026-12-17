import Darwin
import XCTest

final class FanRecoveryTests: XCTestCase {
    private let boot = UUID()
    private let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private let targets: [Int: Float] = [0: 3000, 1: 3150]
    private var store: FanRecoveryStore {
        FanRecoveryStore(directory: directory, bootSession: boot, owner: geteuid())
    }

    override func tearDownWithError() throws {
        if FileManager.default.fileExists(atPath: directory.path) {
            try FileManager.default.removeItem(at: directory)
        }
    }

    func testLaunchDaemonRestartsAfterAbnormalExitOnly() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let url = root.appendingPathComponent("FanitoHelper/com.seaony.Fanito.helper.plist")
        let plist = try XCTUnwrap(NSDictionary(contentsOf: url))
        XCTAssertEqual(plist["KeepAlive"] as? [String: Bool], ["SuccessfulExit": false])
    }

    func testSameBootRestartRestoresBeforeListeningAndClearsOnlyOnConfirmation() throws {
        let clock = VirtualClock()
        let smc = FakeSMC.appleSilicon(clock: clock)
        smc.setKey("Ftst", [1])
        smc.setKey("F0Md", [1])
        smc.setKey("F1Md", [1])
        try store.prepare(targets: targets, mode: "F%dMd")
        let service = FanitoHelperService(recovery: store, protection: FanProtection(), makeDriver: {
            FanHardwareDriver(store: smc, clock: clock.driverClock, abort: $0)
        })
        service.recoverBeforeListening()
        XCTAssertEqual(smc.bytes("Ftst"), [0])
        XCTAssertEqual(smc.bytes("F0Md"), [0])
        XCTAssertEqual(smc.bytes("F1Md"), [0])
        XCTAssertNil(try store.pending())
    }

    func testUnconfirmedStartupHandBackKeepsEvidence() throws {
        let clock = VirtualClock()
        let smc = FakeSMC.appleSilicon(clock: clock)
        smc.setKey("F0Md", [1])
        smc.writeFailures["F0Md"] = FakeSMC.rejected
        try store.prepare(targets: targets, mode: "F%dMd")
        let service = FanitoHelperService(recovery: store, protection: FanProtection(), makeDriver: {
            FanHardwareDriver(store: smc, clock: clock.driverClock, abort: $0)
        })
        service.recoverBeforeListening()
        XCTAssertTrue(smc.writeAttempts.contains("F0Md"))
        XCTAssertNotNil(try store.pending())
        smc.writeFailures.removeAll()
        XCTAssertTrue(service.restoreForShutdown())
        XCTAssertNil(try store.pending())
    }

    func testRecoveryRecordIsPrivateAtomicAndBoundToThisBoot() throws {
        XCTAssertNil(try store.pending())
        try store.prepare(targets: targets, mode: "FS! ")
        let first = try XCTUnwrap(store.pending())
        XCTAssertEqual(first.fans, [0, 1])
        XCTAssertEqual(first.mode, "FS! ")
        XCTAssertEqual(first.bootSession, boot)
        let url = directory.appendingPathComponent("recovery.json")
        let original = try FileHandle(forReadingFrom: url)
        defer { try? original.close() }
        let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
        XCTAssertEqual(attrs[.posixPermissions] as? Int, 0o600)
        try store.prepare(targets: [0: 3100, 1: 3150], mode: "FS! ")
        XCTAssertNotEqual(try store.pending()?.fingerprint, first.fingerprint)
        let data = try XCTUnwrap(original.readToEnd())
        XCTAssertEqual(try JSONDecoder().decode(FanRecoveryRecord.self, from: data), first)
        XCTAssertNil(try FanRecoveryStore(directory: directory, bootSession: UUID(), owner: geteuid()).pending())
    }

    func testUnavailableBootIDOrUntrustedDirectoryBlocksControl() throws {
        let missing = FanRecoveryStore(directory: directory, bootSession: nil, owner: geteuid())
        XCTAssertThrowsError(try missing.prepare(targets: targets, mode: "F%dMd"))
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o777], ofItemAtPath: directory.path)
        XCTAssertThrowsError(try store.prepare(targets: targets, mode: "F%dMd"))
        XCTAssertThrowsError(try store.pending())
    }

    func testSymlinkCannotRedirectRecoveryWrites() throws {
        let other = directory.appendingPathExtension("other")
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: other) }
        try FileManager.default.createSymbolicLink(at: directory, withDestinationURL: other)
        XCTAssertThrowsError(try store.prepare(targets: targets, mode: "F%dMd"))
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: other.path).isEmpty)
    }

    func testDamagedOrSharedRecoveryFileNeverLooksLikeAnIdleService() throws {
        try store.prepare(targets: targets, mode: "F%dMd")
        let url = directory.appendingPathComponent("recovery.json")
        try FileManager.default.setAttributes([.posixPermissions: 0o666], ofItemAtPath: url.path)
        XCTAssertThrowsError(try store.pending())
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        try Data("{".utf8).write(to: url)
        XCTAssertThrowsError(try store.pending())
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
    }

    func testProtectionLatchOutlivesConfirmedReleaseAndServiceRestartButNotReboot() throws {
        try store.prepare(targets: targets, mode: "F%dMd")
        try store.saveFault("heavyPressure")
        try store.clear()
        let restarted = FanRecoveryStore(directory: directory, bootSession: boot, owner: geteuid())
        XCTAssertEqual(try restarted.loadFault(), "heavyPressure")
        XCTAssertNil(try restarted.pending())
        try restarted.saveFault("fan1.stalled")
        XCTAssertEqual(try store.loadFault(), "fan1.stalled")
        try restarted.clearFault()
        XCTAssertNil(try store.loadFault())
        try restarted.saveFault("hotspot")
        let rebooted = FanRecoveryStore(directory: directory, bootSession: UUID(), owner: geteuid())
        XCTAssertNil(try rebooted.loadFault())
    }

    func testProtectionLatchRejectsUntrustedInputWithoutLosingRecoveryInstructions() throws {
        try store.prepare(targets: targets, mode: "F%dMd")
        try store.saveFault("pressureUnavailable")
        XCTAssertThrowsError(try store.saveFault("fan99.stalled"))
        XCTAssertThrowsError(try store.saveFault("/Users/name"))
        XCTAssertEqual(try store.loadFault(), "pressureUnavailable")
        let url = directory.appendingPathComponent("protection.json")
        let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
        XCTAssertEqual(attrs[.posixPermissions] as? Int, 0o600)
        try FileManager.default.setAttributes([.posixPermissions: 0o666], ofItemAtPath: url.path)
        XCTAssertThrowsError(try store.loadFault())
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        try Data("{".utf8).write(to: url)
        XCTAssertThrowsError(try store.loadFault())
        XCTAssertEqual(try store.pending()?.fans, [0, 1])
        try store.clearFault()
        XCTAssertNotNil(try store.pending())
    }

    @MainActor
    func testUnavailablePowerObserversRetryUntilRegistered() throws {
        var available = false
        var legacyAttempts = 0
        var results: [Bool] = []
        var timers: [Timer] = []
        let api = IOPMConnectionAPI(
            create: { _, _, output in
                guard available else { return -1 }
                output.pointee = OpaquePointer(bitPattern: 1)
                return 0
            },
            setNotification: { _, _, _ in 0 },
            scheduleWithRunLoop: { _, _, _ in 0 },
            unscheduleFromRunLoop: { _, _, _ in 0 },
            acknowledgeEvent: { _, _ in 0 },
            release: { _ in 0 }
        )
        let observer = SystemPowerObserver(name: "FanitoHelperTests", capabilityAPI: api,
                                           registerLegacy: { _, _, _, _ in legacyAttempts += 1; return 0 }) { _ in }
        let monitor = PowerMonitoring(observer: observer, schedule: { timers.append($0) })
        defer { withExtendedLifetime(monitor) {} }
        monitor.start { results.append($0) }
        XCTAssertEqual(results, [false])
        XCTAssertEqual(legacyAttempts, 1)
        let first = try XCTUnwrap(timers.first)
        XCTAssertGreaterThan(first.tolerance, 0)
        first.fire()
        XCTAssertEqual(legacyAttempts, 2)
        XCTAssertEqual(results, [false, false])
        available = true
        try XCTUnwrap(timers.last).fire()
        XCTAssertEqual(results, [false, false, true])
        XCTAssertEqual(timers.count, 2)
        XCTAssertEqual(observer.transport, .capabilityConnection)
    }
}
