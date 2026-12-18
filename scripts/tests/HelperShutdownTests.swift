import Foundation
import IOKit
import Synchronization

// 模拟升级替换旧 App，启动后再读原签名会失败。
enum OwnCodeSignature {
    static let team = Mutex<String?>(nil)
    static func teamIdentifier() -> String? { team.withLock { $0 } }
}

// 只在服务的硬件队列里操作，测试等待回调或同步退出后再读结果。
private final class FakeStore: SMCKeyStore {
    var modes: [UInt8]
    var targets: [Float]
    var writes: [String] = []
    var failSecondTarget = false
    var refuseSecondRelease = false
    var refuseForceTestClear = false
    var legacyMask: UInt8?
    var forceTest: UInt8 = 0
    var restores = 0
    var stuckUnlock = false
    var refusedReleases = 0
    let unlocking = DispatchSemaphore(value: 0)

    init(fanCount: Int = 1) {
        modes = Array(repeating: 0, count: fanCount)
        targets = Array(repeating: 0, count: fanCount)
    }

    func service() -> FanitoHelperService {
        FanitoHelperService(protection: FanProtection(), makeDriver: { abort in
            FanHardwareDriver(store: self, unlockTiming: .init(
                settle: 0, deadline: 1, pollInterval: 0.005, releaseDeadline: 0.025
            ), abort: abort)
        })
    }

    func read(_ name: String) throws -> FanitoSMCValue {
        var value = FanitoSMCValue()
        value.data_size = 1
        value.data_type = 0x75693820 // ui8
        if let legacyMask {
            switch name {
            case "F0md", "F0Md", "F1md", "F1Md", "Ftst": throw FanHardwareError.operation(name, FanHardwareError.keyNotFoundCode)
            case "FS! ":
                value.data_size = 2
                value.data_type = 0x75693136 // ui16
                value.bytes.1 = legacyMask
                return value
            default: break
            }
        }
        switch name {
        case "FNum":
            value.bytes.0 = UInt8(modes.count)
        case "F0md": value.bytes.0 = modes[0]
        case "F1md": value.bytes.0 = modes[1]
        case "Ftst": value.bytes.0 = forceTest
        // 两种常见固件格式分别模拟在不同风扇上，并给它们不同的转速范围。
        case "F0Mn", "F0Mx", "F0Tg":
            value.data_size = 2
            value.data_type = 0x66706532 // fpe2
            let raw = UInt16((name == "F0Mn" ? 1200 : name == "F0Mx" ? 5000 : targets[0]) * 4)
            value.bytes.0 = UInt8(raw >> 8)
            value.bytes.1 = UInt8(raw & 0xff)
        case "F1Mn", "F1Mx", "F1Tg":
            value.data_size = 4
            value.data_type = 0x666c7420 // flt
            let rpm: Float = name == "F1Mn" ? 1800 : name == "F1Mx" ? 5700 : targets[1]
            withUnsafeMutableBytes(of: &value.bytes) { $0.storeBytes(of: rpm, as: Float.self) }
        default: throw FanHardwareError.operation(name, FanHardwareError.keyNotFoundCode)
        }
        return value
    }

    func write(_ name: String, _ value: FanitoSMCValue) throws {
        writes.append(name)
        switch name {
        case "FS! ": legacyMask = value.bytes.1
        case "Ftst":
            if value.bytes.0 == 0, refuseForceTestClear { return }
            forceTest = value.bytes.0
        case "F0md", "F1md":
            if value.bytes.0 == 1, stuckUnlock {
                unlocking.signal()
                return
            }
            if value.bytes.0 == 0, refusedReleases > 0 {
                refusedReleases -= 1
                return
            }
            if name == "F1md", value.bytes.0 == 0, refuseSecondRelease { return }
            modes[name == "F0md" ? 0 : 1] = value.bytes.0
            if value.bytes.0 == 0 { restores += 1 }
        case "F0Tg":
            targets[0] = Float(value.bytes.0) * 64 + Float(value.bytes.1) / 4
        case "F1Tg":
            if failSecondTarget {
                failSecondTarget = false
                throw FanHardwareError.operation(name, 0x10082)
            }
            targets[1] = withUnsafeBytes(of: value.bytes) { $0.loadUnaligned(as: Float.self) }
        default: throw FanHardwareError.invalidValue(name)
        }
    }
}

private final class SessionProbe {
    let service: FanitoHelperService
    let session: FanSession
    var sequence: UInt64 = 0

    init(_ service: FanitoHelperService) {
        self.service = service
        session = service.makeSession(uid: 501)
        let ready = DispatchSemaphore(value: 0)
        session.hello(try! JSONEncoder().encode(ControlRequest())) { data in
            let receipt = try! JSONDecoder().decode(ControlReceipt.self, from: data)
            precondition(receipt.lease != nil && receipt.generation > 0 && receipt.rejection == nil)
            ready.signal()
        }
        precondition(ready.wait(timeout: .now() + 2) == .success)
    }

    func send(_ targets: [Int: Float]? = nil, reply: @escaping @Sendable (ControlReceipt) -> Void) {
        sequence += 1
        let stamp = SampleStamp(epoch: 1, sampleID: sequence, capturedAt: ProcessInfo.processInfo.systemUptime)
        let request = ControlRequest(lease: session.lease, generation: session.generation, sequence: sequence,
                                     sample: stamp, targets: targets ?? [:])
        let method = targets == nil ? session.release : service.phase == .controlled ? session.apply : session.acquire
        method(try! JSONEncoder().encode(request)) { reply(try! JSONDecoder().decode(ControlReceipt.self, from: $0)) }
    }
}

@main
private enum HelperShutdownTests {
    private static func check(_ condition: Bool, _ message: String, line: Int = #line) {
        if !condition {
            print("第 \(line) 行失败：\(message)")
            exit(1)
        }
    }

    private static func expect(
        _ client: SessionProbe, _ targets: [Int: Float]? = nil, error: HelperControlFailure.Code? = nil,
        fan: Int? = nil, key: String? = nil, rejection: ControlRejection? = nil, line: Int = #line
    ) {
        let done = DispatchSemaphore(value: 0)
        client.send(targets) { receipt in
            let failure = receipt.failure
            check(failure?.code == error && failure?.fanIndex == fan && failure?.smcKey == key &&
                  receipt.rejection == rejection, "服务回复与预期不符，\(receipt)", line: line)
            done.signal()
        }
        check(done.wait(timeout: .now() + 2) == .success, "服务回复超时", line: line)
    }

    static func main() {
        let tests = [
            testSignatureAtLaunch, testReconnect, testRejectedBatches, testLimits, testPartialFailure, testRefusedRelease,
            testStuckForceTest, testLegacyMask, testDisconnect, testSleepAndWake, testShutdown,
        ]
        for test in tests { test() }
        print("控制服务假驱动测试通过，共 \(tests.count) 组场景")
    }

    private static func testSignatureAtLaunch() {
        OwnCodeSignature.team.withLock { $0 = "TESTTEAM01" }
        let service = FakeStore().service()
        OwnCodeSignature.team.withLock { $0 = nil }
        let listener = NSXPCListener.anonymous()
        let connection = NSXPCConnection(listenerEndpoint: listener.endpoint)
        defer { connection.invalidate() }
        check(service.listener(listener, shouldAcceptNewConnection: connection), "覆盖更新后仍应能设置原团队的签名要求")
        let unsigned = FakeStore().service()
        let rejected = NSXPCConnection(listenerEndpoint: listener.endpoint)
        defer { rejected.invalidate() }
        check(!unsigned.listener(listener, shouldAcceptNewConnection: rejected), "启动时没有签名团队应拒绝连接")
    }

    private static func testReconnect() {
        for code in [
            MACH_SEND_INVALID_DEST, MACH_SEND_INVALID_RIGHT, MIG_SERVER_DIED,
            kIOReturnNoDevice, kIOReturnNotOpen, kIOReturnNotAttached, kIOReturnOffline,
        ] {
            var calls = 0
            var reopens = 0
            let result = AppleSMCKeyStore.reconnecting({
                calls += 1
                return calls == 1 ? code : 0
            }, reopen: {
                reopens += 1
                return 0
            })
            check(result == 0 && calls == 2 && reopens == 1, "断连错误 \(code) 应重连并重试一次")
        }
        for code in [kIOReturnBusy, FanHardwareError.keyNotFoundCode, 0x10082] {
            var reopens = 0
            let result = AppleSMCKeyStore.reconnecting({ code }, reopen: {
                reopens += 1
                return 0
            })
            check(result == code && reopens == 0, "非断连错误 \(code) 不应重连")
        }
    }

    private static func testRejectedBatches() {
        let store = FakeStore(fanCount: 2)
        let service = store.service()
        let client = SessionProbe(service)
        expect(client, [0: 2000], error: .invalidRequest)
        expect(client, [0: 2000, 2: 2100], rejection: .invalidRequest)
        expect(client, [:], rejection: .invalidRequest)
        expect(client, [0: 2000, 1: -1], rejection: .invalidRequest)
        // 字典批次不再有两列长度错位问题，编码器必须拒绝非有限目标。
        for target: Float in [.nan, .infinity] {
            check((try? JSONEncoder().encode(ControlRequest(targets: [0: target]))) == nil, "不应编码非法浮点数")
        }
        let done = DispatchSemaphore(value: 0)
        client.session.acquire(Data("invalid".utf8)) { data in
            check((try? JSONDecoder().decode(ControlReceipt.self, from: data))?.rejection == .invalidRequest, "拒绝坏包")
            done.signal()
        }
        check(done.wait(timeout: .now() + 2) == .success, "损坏请求未得到回执")
        check(store.writes.isEmpty, "无效请求不能触发任何硬件写入")
    }

    private static func testLimits() {
        let store = FakeStore(fanCount: 2)
        let service = store.service()
        let client = SessionProbe(service)
        expect(client, [1: 8000, 0: 0])
        check(store.modes == [1, 1] && store.forceTest == 1, "未接管全部风扇")
        check(store.targets == [1200, 5700], "反向传入的目标应按各自转速范围限幅")
        expect(client, [0: 8000, 1: 0])
        check(store.targets == [5000, 1800], "两台风扇不能共用同一范围")
        expect(client, [0: 2800.25, 1: 3200.4])
        check(store.targets == [2800.25, 3200], "fpe2 应保留四分之一转，浮点风扇只写整转")
        check(store.writes.filter { $0 == "Ftst" }.count == 1, "解锁后不应重复置位 Ftst")
    }

    private static func testPartialFailure() {
        let store = FakeStore(fanCount: 2)
        store.failSecondTarget = true
        let service = store.service()
        let client = SessionProbe(service)
        expect(client, [0: 3000, 1: 3500], error: .smcOperationFailed, key: "F1Tg")
        check(store.writes.filter { $0 == "F0Tg" }.count == 2, "首台风扇应经历写入和回滚")
        check(store.modes == [0, 0] && store.forceTest == 0 && store.targets == [0, 0], "第二台失败后未整机回滚")
    }

    private static func testRefusedRelease() {
        let store = FakeStore(fanCount: 2)
        let service = store.service()
        let client = SessionProbe(service)
        expect(client, [0: 2800, 1: 4800])
        // 模式写入返回成功，但读回时第二台仍在手动。
        store.refuseSecondRelease = true
        expect(client, error: .handBackRefused, fan: 1)
        check(store.modes == [0, 1] && store.targets == [0, 4800], "未确认交还的风扇必须保留原目标")
        store.refuseSecondRelease = false
        expect(client)
        check(store.modes == [0, 0] && store.targets == [0, 0], "硬件恢复后应能再次交还")
    }

    private static func testStuckForceTest() {
        let store = FakeStore()
        let service = store.service()
        let client = SessionProbe(service)
        expect(client, [0: 2500])
        store.refuseForceTestClear = true
        expect(client, error: .handBackRefused, key: "Ftst")
        check(store.modes == [0] && store.forceTest == 1, "模式已退回自动，Ftst 仍需重试")
        store.refuseForceTestClear = false
        service.prepareForSleep()
        check(store.forceTest == 0, "交还失败后睡前应再次清理 Ftst")
    }

    private static func testLegacyMask() {
        let store = FakeStore(fanCount: 2)
        store.legacyMask = 0
        let service = store.service()
        let client = SessionProbe(service)
        expect(client, [0: 2000, 1: 3200])
        check(store.legacyMask == 3 && store.targets == [2000, 3200], "第二台风扇的强制位不能覆盖第一台")
        expect(client)
        check(store.legacyMask == 0 && store.targets == [0, 0], "旧机型交还应清除全部强制位和目标")
    }

    private static func testDisconnect() {
        let store = FakeStore()
        let service = store.service()
        let client = SessionProbe(service)
        expect(client, [0: 2400])
        service.clientDidDisconnect(client.session.lease)
        service.waitForHardware()
        expect(SessionProbe(service), [0: 3600])
        check(store.restores == 1 && store.targets == [3600], "控制者断开应先交还，再执行新连接的目标")
    }

    private static func testSleepAndWake() {
        let store = FakeStore()
        let service = store.service()
        let client = SessionProbe(service)
        expect(client, [0: 3200])
        service.prepareForSleep()
        check(store.modes == [0] && store.forceTest == 0 && store.targets == [0], "睡前未交还")
        let before = store.writes
        expect(client, [0: 2800], rejection: .sleeping)
        check(store.writes == before, "睡眠期间不应接管")
        service.systemDidWake()
        expect(client, [0: 2600])
        check(store.modes == [1] && store.targets == [2600], "唤醒后应执行新目标")
    }

    private static func testShutdown() {
        for scenario in ["接管中", "已交还", "首次交还失败", "解锁中"] {
            let store = FakeStore()
            store.stuckUnlock = scenario == "解锁中"
            let service = store.service()
            let client = SessionProbe(service)
            let interrupted = DispatchSemaphore(value: 0)
            if store.stuckUnlock {
                client.send([0: 2500]) { receipt in
                    if receipt.failure?.code == .systemSleeping {
                        interrupted.signal()
                    }
                }
                check(store.unlocking.wait(timeout: .now() + 2) == .success, "未进入解锁流程")
            } else {
                expect(client, [0: 2500])
            }
            if scenario == "已交还" { expect(client) }
            if scenario == "首次交还失败" { store.refusedReleases = 2 }
            check(service.restoreForShutdown(), "最终交还应读回成功")
            check(store.refusedReleases == 0, "两轮失败后必须再次尝试交还")
            if store.stuckUnlock {
                check(interrupted.wait(timeout: .now()) == .success, "退出时应中止解锁，不能等到超时")
            }
            check(store.restores == 1, "\(scenario)共交还 \(store.restores) 次，应为 1 次")
            check(store.modes == [0] && store.forceTest == 0, "\(scenario)未交还")
            let rejected = DispatchSemaphore(value: 0)
            client.send([0: 2500]) { if $0.rejection == .shuttingDown { rejected.signal() } }
            check(rejected.wait(timeout: .now() + 0.3) == .success, "退出后应拒绝接管")
        }
    }
}
