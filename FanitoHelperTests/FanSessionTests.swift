import Foundation
import os
import XCTest

// 测试只绑定匿名端点。连接身份、失效回调、协议解码都复用服务实现。
private final class TestListener: NSObject, NSXPCListenerDelegate {
    let service: FanitoHelperService
    let listener = NSXPCListener.anonymous()

    init(_ service: FanitoHelperService) {
        self.service = service
        super.init()
        listener.delegate = self
        listener.resume()
    }

    deinit { listener.invalidate() }

    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        service.exportSession(to: connection)
    }
}

final class Peer {
    let connection: NSXPCConnection
    let proxy: FanitoHelperProtocol
    let hello: ControlReceipt
    var sequence: UInt64 = 0

    fileprivate init(_ host: TestListener) throws {
        connection = NSXPCConnection(listenerEndpoint: host.listener.endpoint)
        connection.remoteObjectInterface = NSXPCInterface(with: FanitoHelperProtocol.self)
        connection.resume()
        proxy = try XCTUnwrap(connection.remoteObjectProxy as? FanitoHelperProtocol)
        hello = try Self.call(ControlRequest(), proxy.hello)
    }

    deinit { connection.invalidate() }

    func request(_ time: TimeInterval, targets: [Int: Float] = [:], explicit: Bool = false) -> ControlRequest {
        sequence += 1
        return ControlRequest(lease: hello.lease, generation: hello.generation, sequence: sequence,
                              sample: SampleStamp(epoch: 1, sampleID: sequence, capturedAt: time),
                              targets: targets, explicit: explicit)
    }

    typealias Method = (Data, @escaping @Sendable (Data) -> Void) -> Void

    static func call(_ request: ControlRequest, _ method: Method) throws -> ControlReceipt {
        let done = DispatchSemaphore(value: 0)
        let output = OSAllocatedUnfairLock<Data?>(initialState: nil)
        method(try JSONEncoder().encode(request)) { reply in
            output.withLock { $0 = reply }
            done.signal()
        }
        guard done.wait(timeout: .now() + 2) == .success else { throw CocoaError(.xpcConnectionInterrupted) }
        return try JSONDecoder().decode(ControlReceipt.self, from: XCTUnwrap(output.withLock { $0 }))
    }
}

private final class Rig {
    let clock = VirtualClock()
    let smc: FakeSMC
    let time = OSAllocatedUnfairLock<TimeInterval>(initialState: 100)
    let pressure = OSAllocatedUnfairLock<Int?>(initialState: 0)
    let service: FanitoHelperService
    let host: TestListener
    let targets: [Int: Float] = [0: 2400, 1: 3000]

    init(powerReady: Bool = true) {
        let smc = FakeSMC.appleSilicon(clock: clock)
        self.smc = smc
        let pressure = self.pressure
        let time = self.time
        let clock = self.clock
        service = FanitoHelperService(
            powerReady: powerReady, protection: FanProtection(pressure: { pressure.withLock { $0 } }),
            makeDriver: { FanHardwareDriver(store: smc, clock: clock.driverClock, abort: $0) },
            launchBuild: "42", now: { time.withLock { $0 } }
        )
        host = TestListener(service)
    }

    func tick(_ now: TimeInterval) {
        time.withLock { $0 = now }
        service.poll()
        service.waitForHardware()
        if service.phase == .releasing { service.waitForHardware() }
    }
}

final class FanSessionTests: XCTestCase {
    func testAnonymousClientsCannotStealOrReleaseAndLateDisconnectIsHarmless() throws {
        let rig = Rig()
        let a = try Peer(rig.host)
        let b = try Peer(rig.host)
        XCTAssertNotNil(a.hello.lease)
        XCTAssertNotEqual(a.hello.lease, b.hello.lease)
        XCTAssertNotEqual(a.hello.generation, b.hello.generation)
        XCTAssertEqual(try Peer.call(ControlRequest(version: 1), a.proxy.hello).rejection, .incompatible)
        let first = a.request(100, targets: rig.targets)
        let receipt = try Peer.call(first, a.proxy.acquire)
        XCTAssertEqual(receipt.phase, .controlled)
        XCTAssertEqual(receipt.targets, rig.targets)
        XCTAssertEqual(receipt.modes, [0: 1, 1: 1])
        let count = rig.smc.writeLog.count
        XCTAssertEqual(try Peer.call(first, a.proxy.acquire), receipt)
        XCTAssertEqual(try Peer.call(first, b.proxy.apply).rejection, .invalidRequest)
        XCTAssertEqual(try Peer.call(b.request(100, targets: rig.targets), b.proxy.acquire).rejection, .ownedByAnotherSession)
        XCTAssertEqual(try Peer.call(b.request(100), b.proxy.release).rejection, .ownedByAnotherSession)
        XCTAssertEqual(rig.smc.writeLog.count, count)
        XCTAssertEqual(try Peer.call(a.request(100), a.proxy.release).phase, .released)
        XCTAssertEqual(try Peer.call(b.request(100, targets: rig.targets), b.proxy.acquire).phase, .controlled)
        a.connection.invalidate()
        rig.service.clientDidDisconnect(try XCTUnwrap(a.hello.lease))
        rig.service.waitForHardware()
        XCTAssertEqual(rig.smc.bytes("F0Md"), [1])
        b.connection.invalidate()
        let until = ProcessInfo.processInfo.systemUptime + 2
        while rig.service.phase != .released && ProcessInfo.processInfo.systemUptime < until {
            Thread.sleep(forTimeInterval: 0.005)
        }
        XCTAssertEqual(rig.service.phase, .released)
        XCTAssertEqual(rig.smc.bytes("F0Md"), [0])
    }

    func testReplayAndExpiredSamplesCannotExtendLeaseOnLiveConnection() throws {
        let rig = Rig()
        let a = try Peer(rig.host)
        XCTAssertEqual(try Peer.call(a.request(84, targets: rig.targets), a.proxy.acquire).rejection, .staleSample)
        XCTAssertEqual(try Peer.call(a.request(101, targets: rig.targets), a.proxy.acquire).rejection, .staleSample)
        let first = a.request(100, targets: rig.targets)
        XCTAssertEqual(try Peer.call(first, a.proxy.acquire).phase, .controlled)
        rig.tick(108)
        let replay = ControlRequest(lease: a.hello.lease, generation: a.hello.generation, sequence: 4, sample: first.sample)
        XCTAssertEqual(try Peer.call(replay, a.proxy.renew).rejection, .staleSample)
        XCTAssertEqual(try Peer.call(a.request(108), a.proxy.renew).rejection, .staleSequence)
        XCTAssertEqual(try Peer.call(a.request(100), a.proxy.renew).rejection, .staleSample)
        rig.tick(110)
        XCTAssertEqual(rig.service.phase, .released)
        XCTAssertEqual(rig.smc.bytes("Ftst"), [0])
        XCTAssertEqual(try Peer.call(a.request(110), a.proxy.renew).rejection, .leaseExpired)
        XCTAssertEqual(try Peer.call(a.request(100, targets: rig.targets), a.proxy.acquire).rejection, .staleSample)
    }

    func testApplyingANewTargetWithTheSameObservationDoesNotRenewTheLease() throws {
        let rig = Rig()
        let a = try Peer(rig.host)
        let first = a.request(100, targets: rig.targets)
        XCTAssertEqual(try Peer.call(first, a.proxy.acquire).phase, .controlled)
        rig.tick(108)
        var change = a.request(108, targets: [0: 3000, 1: 3400])
        change.sample = first.sample
        let receipt = try Peer.call(change, a.proxy.apply)
        XCTAssertEqual(receipt.targets, change.targets)
        XCTAssertEqual(try Peer.call(change, a.proxy.apply), receipt)
        rig.tick(110)
        XCTAssertEqual(rig.service.phase, .released)
    }

    func testSimultaneousSleepAndExpiryOnlyHandsBackOnce() throws {
        let rig = Rig()
        let a = try Peer(rig.host)
        XCTAssertEqual(try Peer.call(a.request(100, targets: rig.targets), a.proxy.acquire).phase, .controlled)
        rig.time.withLock { $0 = 110 }
        rig.service.poll()
        rig.service.prepareForSleep()
        XCTAssertEqual(rig.smc.writes(to: "F0Md").filter { $0 == [0] }.count, 1)
        XCTAssertEqual(try Peer.call(a.request(110, targets: rig.targets), a.proxy.acquire).rejection, .sleeping)
    }

    func testUnknownSleepReadinessAndIndependentHeatLatch() throws {
        let rig = Rig(powerReady: false)
        let a = try Peer(rig.host)
        XCTAssertEqual(try Peer.call(a.request(100, targets: rig.targets), a.proxy.acquire).rejection, .protectionUnavailable)
        XCTAssertTrue(rig.smc.writeLog.isEmpty)
        rig.service.setPowerReady(true)
        XCTAssertEqual(try Peer.call(a.request(100, targets: rig.targets), a.proxy.acquire).phase, .controlled)
        rig.pressure.withLock { $0 = 2 }
        rig.tick(102)
        XCTAssertEqual(rig.smc.bytes("F0Md"), [0])
        rig.pressure.withLock { $0 = 0 }
        let blocked = try Peer.call(a.request(102, targets: rig.targets), a.proxy.acquire)
        XCTAssertNotNil(blocked.fault)
        XCTAssertEqual(blocked.rejection, .protectionTriggered)
        XCTAssertEqual(try Peer.call(a.request(102, targets: rig.targets, explicit: true), a.proxy.acquire).phase, .controlled)
    }

    func testUnconfirmedRollbackKeepsRetryingAndPreventsWrites() throws {
        let rig = Rig()
        let a = try Peer(rig.host)
        rig.smc.writeFailures["F1Tg"] = FakeSMC.rejected
        rig.smc.didWrite = { [weak smc = rig.smc] key in
            if key == "F0Tg" { smc?.writeFailures["F0Md"] = FakeSMC.timeout }
        }
        let failed = try Peer.call(a.request(100, targets: rig.targets), a.proxy.acquire)
        XCTAssertNotNil(failed.failure)
        XCTAssertTrue(failed.rollbackFailed)
        XCTAssertEqual(failed.phase, .recoveryRequired)
        for i in 1...6 { rig.tick(100 + 60 * Double(i)) }
        XCTAssertEqual(rig.service.phase, .recoveryRequired)
        XCTAssertEqual(try Peer.call(a.request(460, targets: rig.targets), a.proxy.acquire).rejection, .recoveryRequired)
        rig.smc.didWrite = nil
        rig.smc.writeFailures = [:]
        rig.tick(520)
        XCTAssertEqual(rig.service.phase, .released)
        XCTAssertEqual(rig.smc.bytes("F0Md"), [0])
    }
}

private final class GatedStore: SMCKeyStore {
    let smc: FakeSMC
    let waiting = DispatchSemaphore(value: 0)
    let proceed = DispatchSemaphore(value: 0)

    init(_ smc: FakeSMC) { self.smc = smc }
    func read(_ name: String) throws -> FanitoSMCValue { try smc.read(name) }
    func write(_ name: String, _ value: FanitoSMCValue) throws {
        if name == "F0Md", value.bytes.0 == 1 {
            waiting.signal()
            guard proceed.wait(timeout: .now() + 3) == .success else { throw FanHardwareError.interrupted }
        }
        try smc.write(name, value)
    }
}

extension FanSessionTests {
    func testRenewDuringLongUnlockAndDisconnectBeforeLastFan() throws {
        for disconnect in [false, true] {
            let clock = VirtualClock()
            let gate = GatedStore(FakeSMC.appleSilicon(clock: clock))
            let now = OSAllocatedUnfairLock<TimeInterval>(initialState: 100)
            let service = FanitoHelperService(
                protection: FanProtection(),
                makeDriver: { FanHardwareDriver(store: gate, clock: clock.driverClock, abort: $0) },
                now: { now.withLock { $0 } }
            )
            let host = TestListener(service)
            defer { withExtendedLifetime(host) {} }
            let a = try Peer(host)
            let first = a.request(100, targets: [0: 2400, 1: 2800])
            let done = DispatchSemaphore(value: 0)
            let response = OSAllocatedUnfairLock<Data?>(initialState: nil)
            a.proxy.acquire(try JSONEncoder().encode(first)) { data in
                response.withLock { $0 = data }
                done.signal()
            }
            XCTAssertEqual(gate.waiting.wait(timeout: .now() + 2), .success)
            for t in [108.0, 116.0, 124.0] {
                now.withLock { $0 = t }
                XCTAssertEqual(try Peer.call(a.request(t), a.proxy.renew).phase, .applying)
            }
            if disconnect {
                a.connection.invalidate()
                let deadline = ProcessInfo.processInfo.systemUptime + 2
                while service.phase == .applying && ProcessInfo.processInfo.systemUptime < deadline {
                    Thread.sleep(forTimeInterval: 0.005)
                }
                XCTAssertEqual(service.phase, .releasing)
            }
            gate.proceed.signal()
            // 连接已失效时不会收到 XPC 回复，仍须在硬件上读回确认。
            if !disconnect { XCTAssertEqual(done.wait(timeout: .now() + 2), .success) }
            service.waitForHardware()
            XCTAssertEqual(service.phase, disconnect ? .released : .controlled)
            if disconnect {
                XCTAssertFalse(gate.smc.writes(to: "F1Md").contains([1]))
                XCTAssertEqual(gate.smc.bytes("Ftst"), [0])
            } else {
                let data = try XCTUnwrap(response.withLock { $0 })
                let applied = try JSONDecoder().decode(ControlReceipt.self, from: data)
                XCTAssertEqual(applied.sample, first.sample)
                let current = try Peer.call(a.request(124), a.proxy.status)
                XCTAssertEqual(current.sample, SampleStamp(epoch: 1, sampleID: 4, capturedAt: 124))
                let released = try Peer.call(a.request(124), a.proxy.release)
                XCTAssertEqual(released.sample, current.sample)
                XCTAssertNil(try Peer.call(a.request(124), a.proxy.status).sample)
            }
        }
    }

    func testIdleExitExcludesSessionsAndRecovery() {
        let rig = Rig()
        XCTAssertFalse(rig.service.canExit(at: 159.99))
        XCTAssertTrue(rig.service.canExit(at: 160))
        let peer = rig.service.makeSession(uid: 501)
        XCTAssertFalse(rig.service.canExit(at: 220))
        rig.time.withLock { $0 = 220 }
        rig.service.clientDidDisconnect(peer.lease)
        XCTAssertFalse(rig.service.canExit(at: 279.99))
        XCTAssertTrue(rig.service.canExit(at: 280))
    }
}

extension FanSessionTests {
    func testOneStalledFanReleasesTheWholeBatchAndBlocksBackgroundControl() throws {
        let rig = Rig()
        let a = try Peer(rig.host)
        rig.smc.setKey("F0Ac", withUnsafeBytes(of: Float(2400)) { Array($0) }, type: "flt ")
        rig.smc.setKey("F1Ac", [0, 0, 0, 0], type: "flt ")
        XCTAssertEqual(try Peer.call(a.request(100, targets: rig.targets), a.proxy.acquire).phase, .controlled)
        for t in stride(from: 105.0, through: 130.0, by: 5.0) {
            rig.time.withLock { $0 = t }
            _ = try Peer.call(a.request(t), a.proxy.renew)
            rig.tick(t)
        }
        XCTAssertEqual(rig.smc.bytes("F0Md"), [0])
        XCTAssertEqual(rig.smc.bytes("F1Md"), [0])
        let blocked = try Peer.call(a.request(130, targets: rig.targets), a.proxy.acquire)
        XCTAssertEqual(blocked.fault, "fan1.stalled")
        XCTAssertEqual(blocked.rejection, .protectionTriggered)
    }
}

extension FanSessionTests {
    func testProtectionLatchSurvivesIdleExitUntilExplicitAcquisition() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = FanRecoveryStore(directory: directory, bootSession: UUID(), owner: geteuid())
        let clock = VirtualClock()
        let smc = FakeSMC.appleSilicon(clock: clock)
        let pressure = OSAllocatedUnfairLock<Int?>(initialState: 0)
        func launch() -> FanitoHelperService {
            let service = FanitoHelperService(
                recovery: store, protection: FanProtection(pressure: { pressure.withLock { $0 } }),
                makeDriver: { FanHardwareDriver(store: smc, clock: clock.driverClock, abort: $0) },
                now: { 100 }
            )
            service.recoverBeforeListening()
            return service
        }

        do {
            let service = launch()
            let session = service.makeSession(uid: 501)
            let hello = try Peer.call(ControlRequest(), session.hello)
            let request = ControlRequest(lease: hello.lease, generation: hello.generation, sequence: 1,
                                         sample: SampleStamp(epoch: 1, sampleID: 1, capturedAt: 100),
                                         targets: [0: 2400, 1: 2900])
            XCTAssertEqual(try Peer.call(request, session.acquire).phase, .controlled)
            XCTAssertNotNil(try store.pending())
            pressure.withLock { $0 = 2 }
            service.poll()
            service.waitForHardware()
            XCTAssertEqual(smc.bytes("Ftst"), [0])
            XCTAssertNil(try store.pending())
            service.clientDidDisconnect(session.lease)
            XCTAssertTrue(service.canExit(at: 160))
        }
        pressure.withLock { $0 = 0 }
        let service = launch()
        let session = service.makeSession(uid: 502)
        let hello = try Peer.call(ControlRequest(), session.hello)
        XCTAssertEqual(hello.fault, "heavyPressure")
        var request = ControlRequest(lease: hello.lease, generation: hello.generation, sequence: 1,
                                     sample: SampleStamp(epoch: 1, sampleID: 1, capturedAt: 100),
                                     targets: [0: 2500, 1: 3000])
        XCTAssertEqual(try Peer.call(request, session.acquire).rejection, .protectionTriggered)
        request.requestID = UUID()
        request.explicit = true
        request.sequence += 1
        XCTAssertEqual(try Peer.call(request, session.acquire).phase, .controlled)
        XCTAssertTrue(service.restoreForShutdown())
        let next = launch().makeSession(uid: 501)
        XCTAssertNil(try Peer.call(ControlRequest(), next.hello).fault)
    }

    func testRecordDamageAfterAcquisitionCannotDelayHardwareRelease() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = FanRecoveryStore(directory: directory, bootSession: UUID(), owner: geteuid())
        let clock = VirtualClock()
        let smc = FakeSMC.appleSilicon(clock: clock)
        let service = FanitoHelperService(
            recovery: store, protection: FanProtection(),
            makeDriver: { FanHardwareDriver(store: smc, clock: clock.driverClock, abort: $0) },
            now: { 100 }
        )
        service.recoverBeforeListening()
        let session = service.makeSession(uid: 501)
        let hello = try Peer.call(ControlRequest(), session.hello)
        let request = ControlRequest(lease: hello.lease, generation: hello.generation, sequence: 1,
                                     sample: SampleStamp(epoch: 1, sampleID: 1, capturedAt: 100),
                                     targets: [0: 2400, 1: 2900])
        XCTAssertEqual(try Peer.call(request, session.acquire).phase, .controlled)
        try Data("{".utf8).write(to: directory.appendingPathComponent("recovery.json"))
        service.prepareForSleep()
        XCTAssertEqual(smc.bytes("F0Md"), [0])
        XCTAssertEqual(smc.bytes("F1Md"), [0])
        XCTAssertEqual(smc.bytes("Ftst"), [0])
    }
}

extension FanSessionTests {
    func testHotspotOrSensorLossDuringUnlockStopsTheNextFanDespiteRenewals() throws {
        for lost in [false, true] {
            let clock = VirtualClock()
            let gate = GatedStore(FakeSMC.appleSilicon(clock: clock))
            gate.smc.setKey("TC01", withUnsafeBytes(of: Float(45)) { Array($0) }, type: "flt ")
            let now = OSAllocatedUnfairLock<TimeInterval>(initialState: 100)
            let service = FanitoHelperService(
                protection: FanProtection(hotspotKeys: ["TC01"]),
                makeDriver: { FanHardwareDriver(store: gate, clock: clock.driverClock, abort: $0) },
                now: { now.withLock { $0 } }
            )
            let host = TestListener(service)
            defer { withExtendedLifetime(host) {} }
            let peer = try Peer(host)
            let targets: [Int: Float] = [0: 2400, 1: 2800]
            let first = peer.request(100, targets: targets)
            let done = DispatchSemaphore(value: 0)
            let response = OSAllocatedUnfairLock<Data?>(initialState: nil)
            peer.proxy.acquire(try JSONEncoder().encode(first)) { data in
                response.withLock { $0 = data }
                done.signal()
            }

            // 阻塞第一扇的模式写入。每次继续解锁前，App 的续约都有效。
            for time in lost ? [104.0, 109.0, 114.0] : [104.0] {
                guard gate.waiting.wait(timeout: .now() + 2) == .success else {
                    return XCTFail("丢失热点后的保护宽限期不足，或未开始解锁")
                }
                now.withLock { $0 = time }
                let renewal = try Peer.call(peer.request(time), peer.proxy.renew)
                XCTAssertTrue(renewal.succeeded)
                XCTAssertEqual(renewal.phase, .applying)
                if lost {
                    gate.smc.removeKey("TC01")
                    gate.smc.ignoresManualWrites = time < 114
                } else {
                    gate.smc.setKey("TC01", withUnsafeBytes(of: Float(101)) { Array($0) }, type: "flt ")
                }
                gate.proceed.signal()
            }
            XCTAssertEqual(done.wait(timeout: .now() + 2), .success)
            service.waitForHardware()
            let data = try XCTUnwrap(response.withLock { $0 })
            let receipt = try JSONDecoder().decode(ControlReceipt.self, from: data)
            XCTAssertEqual(receipt.fault, lost ? "hotspotUnavailable" : "hotspot")
            XCTAssertEqual(receipt.rejection, lost ? .protectionUnavailable : .protectionTriggered)
            XCTAssertNil(receipt.failure)
            XCTAssertFalse(gate.smc.writes(to: "F1Md").contains([1]))
            XCTAssertEqual(gate.smc.bytes("F0Md"), [0])
            XCTAssertEqual(gate.smc.bytes("Ftst"), [0])
            XCTAssertEqual(service.phase, .released)
            gate.smc.setKey("TC01", withUnsafeBytes(of: Float(45)) { Array($0) }, type: "flt ")
            now.withLock { $0 += 1 }
            let restart = peer.request(now.withLock { $0 }, targets: targets)
            XCTAssertEqual(try Peer.call(restart, peer.proxy.acquire).rejection, .protectionTriggered)
        }
    }
}
