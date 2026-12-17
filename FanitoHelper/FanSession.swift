import Foundation

enum FanCommand: Sendable {
    case hello, acquire, apply, renew, release, status
}

typealias FanReply = @Sendable (ControlReceipt) -> Void

/// 身份在连接建立时固定，消息中的令牌不用于查找其他连接。
final class FanSession: NSObject, FanitoHelperProtocol, Sendable {
    let lease: UUID
    let generation: UInt64
    let uid: uid_t
    var build: String { service.launchBuild }
    private let service: FanitoHelperService

    init(lease: UUID, generation: UInt64, uid: uid_t, service: FanitoHelperService) {
        self.lease = lease
        self.generation = generation
        self.uid = uid
        self.service = service
    }

    func hello(_ data: Data, reply: @escaping @Sendable (Data) -> Void) { send(.hello, data, reply) }
    func acquire(_ data: Data, reply: @escaping @Sendable (Data) -> Void) { send(.acquire, data, reply) }
    func apply(_ data: Data, reply: @escaping @Sendable (Data) -> Void) { send(.apply, data, reply) }
    func renew(_ data: Data, reply: @escaping @Sendable (Data) -> Void) { send(.renew, data, reply) }
    func release(_ data: Data, reply: @escaping @Sendable (Data) -> Void) { send(.release, data, reply) }
    func status(_ data: Data, reply: @escaping @Sendable (Data) -> Void) { send(.status, data, reply) }

    func getBuildVersion(reply: @escaping @Sendable (String) -> Void) { reply(service.launchBuild) }

    func restoreAutomatic(reply: @escaping @Sendable (Bool, String?) -> Void) {
        // 旧服务允许无令牌交还。新服务只接受完成握手后的 release。
        reply(false, HelperControlFailure(code: .invalidRequest, message: "Session required").encodedReply())
    }

    private func send(_ command: FanCommand, _ data: Data, _ reply: @escaping @Sendable (Data) -> Void) {
        let finish: FanReply = { receipt in
            DecisionLog.shared.record(receipt)
            reply((try? JSONEncoder().encode(receipt)) ?? Data())
        }
        guard data.count <= 4096, let request = try? JSONDecoder().decode(ControlRequest.self, from: data) else {
            finish(ControlReceipt(requestID: UUID(), rejection: .invalidRequest))
            return
        }
        service.handle(command, request, from: self, reply: finish)
    }
}

/// 由服务状态锁保护。长解锁时，重复包可在首个回复前到达。
struct FanTranscript {
    struct Entry {
        let command: FanCommand
        let request: ControlRequest
        var waiting: [FanReply]
        var receipt: ControlReceipt?
    }
    var verified = false
    var sequence: UInt64 = 0
    var lastSample: SampleStamp?
    var entries: [Entry] = []

    mutating func finish(_ receipt: ControlReceipt) -> [FanReply] {
        guard let index = entries.firstIndex(where: { $0.request.requestID == receipt.requestID }) else { return [] }
        entries[index].receipt = receipt
        let replies = entries[index].waiting
        entries[index].waiting.removeAll()
        if entries.count > 16, let first = entries.firstIndex(where: { $0.receipt != nil }) {
            entries.remove(at: first)
        }
        return replies
    }
}
