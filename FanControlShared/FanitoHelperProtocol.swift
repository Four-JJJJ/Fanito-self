import Foundation

/// 连接只传定型消息，不允许指定硬件键或任意写入。
@objc nonisolated protocol FanitoHelperProtocol {
    func hello(_ data: Data, reply: @escaping @Sendable (Data) -> Void)
    func acquire(_ data: Data, reply: @escaping @Sendable (Data) -> Void)
    func apply(_ data: Data, reply: @escaping @Sendable (Data) -> Void)
    func renew(_ data: Data, reply: @escaping @Sendable (Data) -> Void)
    func release(_ data: Data, reply: @escaping @Sendable (Data) -> Void)
    func status(_ data: Data, reply: @escaping @Sendable (Data) -> Void)

    // 仅在迁移已发布的旧服务时使用。
    func getBuildVersion(reply: @escaping @Sendable (String) -> Void)
    func restoreAutomatic(reply: @escaping @Sendable (Bool, String?) -> Void)
}

nonisolated enum KeyCapability: String, Codable, Sendable {
    case unknown, absent, present
}

nonisolated enum ControlPhase: String, Codable, Sendable {
    case requested, applying, controlled, releasing, released, unknown, recoveryRequired
}

nonisolated enum ControlRejection: String, Codable, Sendable {
    case incompatible, invalidRequest, ownedByAnotherSession, staleSequence, staleSample
    case leaseExpired, protectionUnavailable, protectionTriggered, recoveryRequired, busy, sleeping, shuttingDown
}

nonisolated struct SampleStamp: Codable, Equatable, Sendable {
    let epoch: UInt64
    let sampleID: UInt64
    let capturedAt: TimeInterval
}

nonisolated struct ControlRequest: Codable, Equatable, Sendable {
    static let currentVersion = 2
    var version = Self.currentVersion
    var requestID = UUID()
    var lease: UUID?
    var generation: UInt64 = 0
    var sequence: UInt64 = 0
    var sample: SampleStamp?
    var targets: [Int: Float] = [:]
    var explicit = false
}

nonisolated struct ControlReceipt: Codable, Equatable, Sendable {
    var version = ControlRequest.currentVersion
    let requestID: UUID
    var build = ""
    var lease: UUID?
    var generation: UInt64 = 0
    var phase: ControlPhase = .released
    var targets: [Int: Float] = [:]
    var modes: [Int: Int] = [:]
    var rejection: ControlRejection?
    var failure: HelperControlFailure?
    var rollbackFailed = false
    var fault: String?
    var durationMS = 0
    var sample: SampleStamp?

    var succeeded: Bool { rejection == nil && failure == nil && !rollbackFailed }
}
