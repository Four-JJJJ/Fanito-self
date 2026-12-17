import os
import XCTest
@testable import Fanito

/// 仅在测试进程内收发 XPC 消息，不注册或查找系统服务。
private final class AnonymousHelper: NSObject, NSXPCListenerDelegate, FanitoHelperProtocol, @unchecked Sendable {
    struct State {
        var connections: [NSXPCConnection] = []
        let lease = UUID()
        var requests: [ControlRequest] = []
        var verbs: [String] = []
        var wrongVersion = false
        var wrongRequest = false
        var failRollback = false
        var releaseRejection: ControlRejection?
        var protectionTriggered = false
        var holdRelease = false
        var pendingRelease: (@Sendable () -> Void)?
        var legacyReleases = 0
        var legacyFailure: String?
        var resets = 0
        var writes: [[Int: Float]] = []
        var restored = 0
        var holdNextBuild = false
        var pendingReply: (@Sendable (String) -> Void)?
        var restoreFailure: String?
    }

    private let listener = NSXPCListener.anonymous()
    let state = OSAllocatedUnfairLock(initialState: State())
    let releaseHeld = XCTestExpectation(description: "交还请求已到达")
    let held = XCTestExpectation(description: "旧连接上的查询已到达")

    func client(timeout: TimeInterval = 2) -> FanHelperClient {
        listener.delegate = self
        listener.resume()
        let client = FanHelperClient(requestTimeout: timeout) { [self] in
            let connection = NSXPCConnection(listenerEndpoint: listener.endpoint)
            state.withLockUnchecked { $0.connections.append(connection) }
            return connection
        }
        client.onConnectionReset = { [self] in state.withLock { $0.resets += 1 } }
        return client
    }

    func stop() {
        let snapshot = state.withLock { $0 }
        snapshot.pendingReply?("late")
        snapshot.connections.forEach { $0.invalidate() }
        listener.invalidate()
    }

    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        connection.exportedInterface = NSXPCInterface(with: FanitoHelperProtocol.self)
        connection.exportedObject = self
        connection.resume()
        return true
    }

    func getBuildVersion(reply: @escaping @Sendable (String) -> Void) {
        let wait = state.withLock {
            guard $0.holdNextBuild else { return false }
            $0.holdNextBuild = false
            $0.pendingReply = reply
            return true
        }
        if wait { held.fulfill() } else { reply("42") }
    }

    private func respond(_ verb: String, _ data: Data, _ reply: @escaping @Sendable (Data) -> Void) {
        guard let request = try? JSONDecoder().decode(ControlRequest.self, from: data) else {
            reply(Data())
            return
        }
        let encoded = state.withLock { state -> Data? in
            state.requests.append(request)
            state.verbs.append(verb)
            if state.protectionTriggered {
                if verb == "acquire" && request.explicit {
                    state.protectionTriggered = false
                } else {
                    return try? JSONEncoder().encode(ControlReceipt(
                        requestID: request.requestID, lease: state.lease, generation: 7,
                        phase: .released, rejection: .protectionTriggered, fault: "heavyPressure"
                    ))
                }
            }
            if verb == "acquire" || verb == "apply" { state.writes.append(request.targets) }
            let releasing = verb == "release"
            if releasing { state.restored += 1 }
            let failure = releasing ? state.restoreFailure.flatMap(HelperControlFailure.decode(reply:)) : nil
            let receipt = ControlReceipt(
                version: state.wrongVersion ? 1 : 2,
                requestID: state.wrongRequest ? UUID() : request.requestID,
                build: "42", lease: state.lease, generation: 7,
                phase: failure != nil || state.failRollback ? .recoveryRequired
                    : (releasing || verb == "hello" || verb == "status" ? .released : .controlled),
                targets: request.targets, modes: request.targets.mapValues { _ in 1 },
                rejection: releasing ? state.releaseRejection : nil,
                failure: failure, rollbackFailed: state.failRollback, sample: request.sample
            )
            let bytes = (try? JSONEncoder().encode(receipt)) ?? Data()
            if releasing && state.holdRelease {
                state.pendingRelease = { reply(bytes) }
                return nil
            }
            return bytes
        }
        if let encoded { reply(encoded) } else { releaseHeld.fulfill() }
    }

    func hello(_ data: Data, reply: @escaping @Sendable (Data) -> Void) { respond("hello", data, reply) }
    func acquire(_ data: Data, reply: @escaping @Sendable (Data) -> Void) { respond("acquire", data, reply) }
    func apply(_ data: Data, reply: @escaping @Sendable (Data) -> Void) { respond("apply", data, reply) }
    func renew(_ data: Data, reply: @escaping @Sendable (Data) -> Void) { respond("renew", data, reply) }
    func status(_ data: Data, reply: @escaping @Sendable (Data) -> Void) { respond("status", data, reply) }
    func release(_ data: Data, reply: @escaping @Sendable (Data) -> Void) { respond("release", data, reply) }

    func restoreAutomatic(reply: @escaping @Sendable (Bool, String?) -> Void) {
        let failure = state.withLock {
            $0.legacyReleases += 1
            return $0.legacyFailure
        }
        reply(failure == nil, failure)
    }
}

final class HelperClientTests: XCTestCase {
    private func sample(_ id: UInt64) -> SampleStamp {
        SampleStamp(epoch: 3, sampleID: id, capturedAt: Double(id) + 100)
    }

    func testSessionBindsOrderedWritesToLeaseGenerationAndFrame() async throws {
        let helper = AnonymousHelper()
        defer { helper.stop() }
        let client = helper.client()
        _ = try await client.runningBuild()
        do {
            _ = try await client.apply([0: 1800], sample: sample(1), explicit: true)
            XCTFail("只有构建号不能接管")
        } catch is HelperClientError {}
        let hello = try await client.verifySession()
        XCTAssertEqual(helper.state.withLock { $0.connections.count }, 2, "允许旧签名的探测连接不得进入新会话")
        _ = try await client.apply([0: 1900], sample: sample(2), explicit: true)
        _ = try await client.renew(sample: sample(3))
        _ = try await client.apply([0: 2200], sample: sample(4), explicit: false)
        try await client.restoreAutomatic()
        _ = try await client.apply([0: 2000], sample: sample(5), explicit: false)
        let (verbs, requests) = helper.state.withLock { ($0.verbs, Array($0.requests.dropFirst())) }
        XCTAssertEqual(verbs, ["hello", "acquire", "renew", "apply", "release", "acquire"])
        XCTAssertEqual(requests.map(\.sequence), [1, 2, 3, 4, 5])
        XCTAssertEqual(requests.map(\.sample), [sample(2), sample(3), sample(4), nil, sample(5)])
        XCTAssertEqual(requests.map(\.explicit), [true, false, false, false, false])
        XCTAssertTrue(requests.allSatisfy { $0.lease == hello.lease && $0.generation == 7 })
        XCTAssertEqual(Set(requests.map(\.requestID)).count, requests.count)
        XCTAssertEqual(helper.state.withLock { $0.legacyReleases }, 0)
    }

    func testStaleOrMismatchedRepliesCannotAuthorizeControl() async throws {
        let helper = AnonymousHelper()
        defer { helper.stop() }
        let client = helper.client()
        helper.state.withLock { $0.wrongVersion = true }
        do {
            _ = try await client.verifySession()
            XCTFail("拒绝旧协议")
        } catch is HelperClientError {}
        helper.state.withLock { $0.wrongVersion = false }
        _ = try await client.verifySession()
        helper.state.withLock { $0.wrongRequest = true }
        do {
            _ = try await client.apply([0: 2000], sample: sample(1), explicit: true)
            XCTFail("不能接受不属于本次请求的回执")
        } catch let error as HelperClientError { XCTAssertTrue(error.isConnectionFailure) }
        do {
            _ = try await client.renew(sample: sample(2))
            XCTFail("可疑回执之后必须重新握手")
        } catch is HelperClientError {}
        XCTAssertFalse(helper.state.withLock { $0.verbs.contains("renew") })
    }

    func testRollbackFailureIsNotAcknowledgedAsSuccess() async throws {
        let helper = AnonymousHelper()
        defer { helper.stop() }
        let client = helper.client()
        _ = try await client.verifySession()
        helper.state.withLock { $0.failRollback = true }
        do {
            _ = try await client.apply([0: 1600], sample: sample(1), explicit: true)
            XCTFail("不能把回滚失败显示为已执行")
        } catch let error as HelperClientError {
            XCTAssertEqual(error.receipt?.rollbackFailed, true)
            XCTAssertEqual(error.receipt?.phase, .recoveryRequired)
        }
    }

    func testProtectionReleaseOnRenewAllowsFirstExplicitReacquisition() async throws {
        let helper = AnonymousHelper()
        defer { helper.stop() }
        let client = helper.client()
        _ = try await client.verifySession()
        _ = try await client.apply([0: 1900], sample: sample(1), explicit: true)
        helper.state.withLock { $0.protectionTriggered = true }
        do {
            _ = try await client.renew(sample: sample(2))
            XCTFail("服务已因过热交还，不能续租")
        } catch let error as HelperClientError {
            XCTAssertEqual(error.receipt?.phase, .released)
            XCTAssertEqual(error.receipt?.rejection, .protectionTriggered)
        }
        let receipt = try await client.apply([0: 2200], sample: sample(3), explicit: true)
        XCTAssertEqual(receipt.phase, .controlled)
        XCTAssertEqual(helper.state.withLock { $0.verbs }, ["hello", "acquire", "renew", "acquire"])
    }

    func testForeignOwnerRejectingReleaseDoesNotLockOutNextAcquire() async throws {
        let helper = AnonymousHelper()
        defer { helper.stop() }
        let client = helper.client()
        _ = try await client.verifySession()
        helper.state.withLock { $0.releaseRejection = .ownedByAnotherSession }
        do {
            try await client.restoreAutomatic()
            XCTFail("另一会话持有时不能报告已交还")
        } catch let error as HelperClientError {
            XCTAssertEqual(error.receipt?.rejection, .ownedByAnotherSession)
        }
        helper.state.withLock { $0.releaseRejection = nil }
        _ = try await client.apply([0: 2000], sample: sample(1), explicit: true)
        XCTAssertEqual(helper.state.withLock { $0.verbs }, ["hello", "release", "acquire"])
    }

    func testUnconfirmedReleaseStillBlocksWritesUntilReleasedStatus() async throws {
        let helper = AnonymousHelper()
        defer { helper.stop() }
        let client = helper.client()
        _ = try await client.verifySession()
        helper.state.withLock { $0.releaseRejection = .busy }
        do {
            try await client.restoreAutomatic()
            XCTFail("服务忙时交还未确认")
        } catch let error as HelperClientError {
            XCTAssertEqual(error.receipt?.rejection, .busy)
        }
        do {
            _ = try await client.apply([0: 2000], sample: sample(1), explicit: true)
            XCTFail("其他交还异常仍要禁止写入")
        } catch is HelperClientError {}
        _ = try await client.status()
        _ = try await client.apply([0: 2000], sample: sample(2), explicit: true)
        _ = try await client.status()
        _ = try await client.apply([0: 2100], sample: sample(3), explicit: false)
        XCTAssertEqual(helper.state.withLock { $0.verbs }, ["hello", "release", "status", "acquire", "status", "acquire"])
    }

    func testStatusCannotUnblockAnInflightRelease() async throws {
        let helper = AnonymousHelper()
        defer { helper.stop() }
        let client = helper.client()
        _ = try await client.verifySession()
        helper.state.withLock { $0.holdRelease = true }
        let task = Task { try await client.restoreAutomatic() }
        await fulfillment(of: [helper.releaseHeld], timeout: 2)
        _ = try await client.status()
        do {
            _ = try await client.apply([0: 2000], sample: sample(1), explicit: true)
            XCTFail("仍在交还时不能重新接管")
        } catch is HelperClientError {}
        let finish = try XCTUnwrap(helper.state.withLock { $0.pendingRelease })
        finish()
        try await task.value
        _ = try await client.apply([0: 2100], sample: sample(2), explicit: true)
        XCTAssertEqual(helper.state.withLock { $0.verbs }, ["hello", "release", "status", "acquire"])
    }

    func testBlockingReleaseTimeoutCannotAcceptLateReply() async throws {
        let helper = AnonymousHelper()
        defer { helper.stop() }
        let client = helper.client()
        _ = try await client.verifySession()
        helper.state.withLock { $0.holdRelease = true }
        let generation = client.connectionGeneration
        XCTAssertFalse(client.restoreAutomaticBlocking(timeout: 0.25))
        let late = try XCTUnwrap(helper.state.withLock { $0.pendingRelease })
        late()
        XCTAssertNotEqual(client.connectionGeneration, generation)
        XCTAssertFalse(client.restoreAutomaticBlocking(timeout: 0.25))
        XCTAssertEqual(helper.state.withLock { $0.restored }, 1)
    }

    func testMigrationRequiresPriorBuildProbeAndConfirmedRelease() async throws {
        let helper = AnonymousHelper()
        defer { helper.stop() }
        let client = helper.client()
        do {
            try await client.restoreBeforeMigration()
            XCTFail("未确认旧版本就发交还")
        } catch is HelperClientError {}
        _ = try await client.runningBuild()
        let generation = client.connectionGeneration
        helper.state.withLock { $0.legacyFailure = "still manual" }
        do {
            try await client.restoreBeforeMigration()
            XCTFail("旧服务未交还前不能迁移")
        } catch is HelperClientError {}
        helper.state.withLock { $0.legacyFailure = nil }
        try await client.restoreBeforeMigration()
        XCTAssertNotEqual(client.connectionGeneration, generation)
        XCTAssertEqual(helper.state.withLock { $0.legacyReleases }, 2)
        XCTAssertTrue(helper.state.withLock { $0.verbs.isEmpty })
        _ = try await client.runningBuild()
        helper.state.withLock {
            $0.legacyFailure = HelperControlFailure(code: .invalidRequest, message: "v2").encodedReply()
        }
        try await client.restoreBeforeMigration()
        XCTAssertEqual(helper.state.withLock { $0.verbs }, ["hello", "release"])
    }

    func testBadCommandRequiresModeWriteEvidence() {
        for (key, operation, stage, locked) in [
            ("F0Md", "write", "mode", true), ("F1md", "write", "mode", true),
            ("F0Tg", "write", "mode", false), ("F0Md", "read", "mode", false),
            ("F0Md", "write", "restore", false), ("F0Mn", "read", "preflight", false)
        ] {
            let failure = HelperControlFailure(code: .smcOperationFailed, smcKey: key, resultCode: 0x10082,
                                               operation: operation, stage: stage, message: "bad command")
            let error = HelperClientError(receipt: ControlReceipt(requestID: UUID(), failure: failure))
            XCTAssertEqual(error.indicatesSMCWriteLockout, locked, key)
        }
    }

    func testInvalidationSynchronouslyRevokesAuthorization() async throws {
        let helper = AnonymousHelper()
        defer { helper.stop() }
        let client = helper.client()
        _ = try await client.runningBuild()
        _ = try await client.verifySession()
        let generation = client.connectionGeneration
        let connection = try XCTUnwrap(helper.state.withLockUnchecked { $0.connections.last })
        connection.invalidationHandler?()
        XCTAssertNotEqual(client.connectionGeneration, generation)
        do {
            _ = try await client.apply([0: 1600], sample: sample(1), explicit: true)
            XCTFail("旧连接失效必须禁止自动重连写入")
        } catch is HelperClientError {}
        XCTAssertTrue(helper.state.withLock { $0.writes.isEmpty })
        XCTAssertEqual(helper.state.withLock { $0.resets }, 1)
    }

    func testInterruptionForcesAnotherHello() async throws {
        let helper = AnonymousHelper()
        defer { helper.stop() }
        let client = helper.client()
        _ = try await client.verifySession()
        let old = try XCTUnwrap(helper.state.withLockUnchecked { $0.connections.first })
        old.interruptionHandler?()
        do {
            _ = try await client.apply([0: 1700], sample: sample(1), explicit: false)
            XCTFail("中断后不能保留写入权限")
        } catch is HelperClientError {}
        _ = try await client.verifySession()
        _ = try await client.apply([0: 1900], sample: sample(2), explicit: true)
        XCTAssertEqual(helper.state.withLock { $0.writes }, [[0: 1900]])
        XCTAssertEqual(helper.state.withLock { $0.resets }, 1)
    }

    func testOldRequestTimeoutCannotInvalidateReplacementConnection() async throws {
        let helper = AnonymousHelper()
        defer { helper.stop() }
        let client = helper.client(timeout: 0.5)
        helper.state.withLock { $0.holdNextBuild = true }
        let oldRequest = Task { try await client.runningBuild() }
        await fulfillment(of: [helper.held], timeout: 2)

        // 断连和旧请求的回复顺序不保证，先模拟断连通知，保留旧请求直到超时。
        let old = try XCTUnwrap(helper.state.withLockUnchecked { $0.connections.first })
        old.invalidationHandler?()
        let version = try await client.runningBuild()
        XCTAssertEqual(version, "42")
        old.interruptionHandler?()
        do {
            _ = try await oldRequest.value
            XCTFail("旧请求应当超时")
        } catch let error as HelperClientError {
            XCTAssertTrue(error.isTimeout)
        }
        _ = try await client.verifySession()
        try await client.restoreAutomatic()
        XCTAssertEqual(helper.state.withLock { $0.resets }, 1)
        XCTAssertEqual(helper.state.withLock { $0.connections.count }, 3)
    }

    func testUnresponsiveConnectionIsDiscardedAndNextRequestReconnects() async throws {
        let helper = AnonymousHelper()
        defer { helper.stop() }
        let client = helper.client(timeout: 0.5)
        helper.state.withLock { $0.holdNextBuild = true }
        do {
            _ = try await client.runningBuild()
            XCTFail("没有回复的查询不应成功")
        } catch let error as HelperClientError {
            XCTAssertTrue(error.isTimeout)
            XCTAssertTrue(error.isConnectionFailure)
        }
        let version = try await client.runningBuild()
        XCTAssertEqual(version, "42")
        XCTAssertEqual(helper.state.withLock { $0.resets }, 1)
        XCTAssertEqual(helper.state.withLock { $0.connections.count }, 2)
    }

    func testTargetsStayPairedAndRestoreRequiresConfirmation() async throws {
        let helper = AnonymousHelper()
        defer { helper.stop() }
        let client = helper.client()
        client.setExpectedFanCount(2)
        let targets: [Int: Float] = [1: 3210, 0: 1740]
        _ = try await client.verifySession()
        let receipt = try await client.apply(targets, sample: sample(1), explicit: true)
        XCTAssertEqual(receipt.targets, targets)
        XCTAssertEqual(helper.state.withLock { $0.writes }, [targets])

        let failure = HelperControlFailure(code: .handBackRefused, fanIndex: 1, message: "still manual")
        helper.state.withLock { $0.restoreFailure = failure.encodedReply() }
        do {
            try await client.restoreAutomatic()
            XCTFail("硬件拒绝交还时，调用方必须收到具体原因")
        } catch let error as HelperClientError {
            XCTAssertEqual(error.failure, failure)
            XCTAssertFalse(error.isConnectionFailure)
        }
        XCTAssertFalse(client.restoreAutomaticBlocking(timeout: 2))
        helper.state.withLock { $0.restoreFailure = nil }
        XCTAssertTrue(client.restoreAutomaticBlocking(timeout: 2))
        XCTAssertEqual(helper.state.withLock { $0.restored }, 3)
        XCTAssertEqual(helper.state.withLock { $0.connections.count }, 1)
    }

    func testConcurrentRepliesAndLateTimeoutCanOnlyCompleteOnce() {
        let gate = ReplyGate()
        let count = OSAllocatedUnfairLock(initialState: 0)
        DispatchQueue.concurrentPerform(iterations: 16) { _ in
            gate.once { count.withLock { $0 += 1 } }
        }
        XCTAssertEqual(count.withLock { $0 }, 1)

        let timeout = ReplyGate()
        let expired = expectation(description: "没有回复时由超时完成")
        timeout.scheduleTimeout(after: 0) { expired.fulfill() }
        wait(for: [expired], timeout: 2)
        timeout.once { XCTFail("迟到的回复不能重复完成 continuation") }
    }

    func testLockoutAndSleepAreClassifiedByWireCodeOnly() {
        let cases: [(HelperControlFailure.Code, Int32?, Bool, Bool)] = [
            (.smcOperationFailed, 0x10082, false, false),
            (.smcOperationFailed, 0x10084, false, false),
            (.unlockTimeout, nil, true, false),
            (.systemSleeping, nil, false, true),
            (.invalidRequest, nil, false, false),
        ]
        for (code, result, locked, sleeping) in cases {
            let failure = HelperControlFailure(code: code, smcKey: "F0Tg", resultCode: result, message: "test")
            let error = HelperClientError(message: failure.encodedReply())
            XCTAssertEqual(error.failure, failure)
            XCTAssertEqual(error.indicatesSMCWriteLockout, locked)
            XCTAssertEqual(error.isSystemSleeping, sleeping)
        }
        for text in ["SMC lockout 0x10082", HelperControlFailure.marker + "invalid JSON"] {
            let error = HelperClientError(message: text)
            XCTAssertNil(error.failure)
            XCTAssertFalse(error.indicatesSMCWriteLockout)
            XCTAssertEqual(error.userMessage, text)
        }
    }

    func testFailureDecoderRechecksUntrustedFields() throws {
        let json = #"{"code":"SMC_OPERATION_FAILED","smcKey":"F0Tg extra","fanIndex":8,"durationMS":-1,"message":"bad"}"#
        let failure = try XCTUnwrap(HelperControlFailure.decode(reply: HelperControlFailure.marker + json))
        XCTAssertNil(failure.smcKey)
        XCTAssertNil(failure.fanIndex)
        XCTAssertEqual(failure.durationMS, 0)
        let valid = HelperControlFailure(code: .handBackRefused, smcKey: "FS! ", fanIndex: 7, message: "test")
        XCTAssertEqual(HelperControlFailure.decode(reply: valid.encodedReply())?.smcKey, "FS! ")
    }

    func testTimeoutBudgetAllowsSerialUnlockAndRollback() {
        let base = 3.0
        let unlock = FanControlTiming.manualModeUnlockDeadline + FanControlTiming.manualModeUnlockSettle
        let rollback = 3 * FanControlTiming.handBackConfirmDeadline + FanControlTiming.manualModeUnlockSettle
        func budget(_ fans: Int) -> TimeInterval {
            FanControlTiming.writeReplyTimeout(fanCount: fans, base: base)
        }
        XCTAssertGreaterThan(budget(2), base + 2 * unlock + rollback)
        XCTAssertGreaterThanOrEqual(budget(2) - budget(1), unlock)
        XCTAssertEqual(budget(0), budget(1))
        XCTAssertEqual(budget(Int.max), budget(FanControlTiming.maximumFanCount))
    }

    func testBuildComesFromEnclosingAppAndRejectsMalformedValue() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let contents = root.appendingPathComponent("Test.app/Contents")
        let executable = contents.appendingPathComponent("Library/LaunchServices/helper")
        try FileManager.default.createDirectory(at: executable.deletingLastPathComponent(), withIntermediateDirectories: true)
        XCTAssertEqual(HelperLaunchBuild.read(executableURL: executable), "unknown")
        for version in ["12.4-beta+2", "not a build", String(repeating: "1", count: 41)] {
            let data = try PropertyListEncoder().encode(["CFBundleVersion": version])
            try data.write(to: contents.appendingPathComponent("Info.plist"))
            XCTAssertEqual(HelperLaunchBuild.read(executableURL: executable), version == "12.4-beta+2" ? version : "unknown")
        }
    }
}
