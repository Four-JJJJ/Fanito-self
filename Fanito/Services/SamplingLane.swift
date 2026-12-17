import Foundation

/// 超时只结束等待。同步内核调用真正返回之前，保留一个物理名额和一个最新请求。
actor SamplingLane<Value: Sendable> {
    private struct Request: Sendable {
        let id: UInt64
        let deadline: DispatchTime
        let operation: @Sendable () -> Value?
        let continuation: CheckedContinuation<Value?, Never>
        let timeout: Task<Void, Never>
    }

    private let queue: DispatchQueue
    private var generation: UInt64 = 0
    private var running = false
    private var active: Request?
    private var pending: Request?
    var hasPendingRequest: Bool { pending != nil }

    init(label: String) {
        queue = DispatchQueue(label: label, qos: .utility)
    }

    func read(budget: TimeInterval, _ operation: @escaping @Sendable () -> Value?) async -> Value? {
        generation &+= 1
        let id = generation
        return await withCheckedContinuation { continuation in
            let timeout = Task {
                do { try await Task.sleep(for: .seconds(budget)) } catch { return }
                expire(id)
            }
            let request = Request(id: id, deadline: .now() + budget, operation: operation,
                                  continuation: continuation, timeout: timeout)
            if running {
                pending?.timeout.cancel()
                pending?.continuation.resume(returning: nil)
                pending = request
            } else {
                start(request)
            }
        }
    }

    private func start(_ request: Request) {
        running = true
        active = request
        queue.async {
            let value = DispatchTime.now() < request.deadline ? request.operation() : nil
            Task { await self.finish(request, value: value) }
        }
    }

    private func finish(_ request: Request, value: Value?) {
        running = false
        if active?.id == request.id {
            active = nil
            request.timeout.cancel()
            request.continuation.resume(returning: .now() < request.deadline ? value : nil)
        }
        if let pending {
            self.pending = nil
            start(pending)
        }
    }

    private func expire(_ id: UInt64) {
        if active?.id == id {
            active?.continuation.resume(returning: nil)
            active = nil
        } else if pending?.id == id {
            pending?.continuation.resume(returning: nil)
            pending = nil
        }
    }
}
