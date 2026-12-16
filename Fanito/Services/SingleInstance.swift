import AppKit

/// 同一个 Fanito 只留一个进程：风扇归属的偏好跨进程共享，后启动的副本会把前一份正在控制的风扇交还。
enum SingleInstance {
    nonisolated struct Candidate: Equatable {
        var pid: pid_t
        var launchDate: Date?
        /// 运行在 DMG、App Translocation 等临时位置
        var isTemporary = false
    }

    nonisolated enum Decision: Equatable {
        case proceed
        /// 让位给已有实例
        case yield
        /// 已有的更早实例都在临时位置，本进程在正式位置：先请它们退出再继续
        case quitOthersThenProceed([Candidate])
    }

    /// 已运行的实例收到后打开设置窗口，只在本 App 内使用。
    static let openSettingsNotification = Notification.Name("com.seaony.Fanito.openSettings")

    /// 有更早启动的其他实例就该让位。同时启动时按启动时间、再按 pid 定先后，不会两个都退出；
    /// 别的实例读不到启动时间时按最早处理；自己读不到（从终端直接执行的进程就是 nil）按「现在」处理，
    /// 不能当成最早而挤掉真正在运行的实例。双方都读不到时按 pid 分先后。
    nonisolated static func shouldYield(own: Candidate, others: [Candidate]) -> Bool {
        let now = Date()
        return others.contains { other in
            guard other.pid != own.pid else { return false }
            let otherDate = other.launchDate ?? .distantPast
            let ownDate = own.launchDate ?? (other.launchDate == nil ? .distantPast : now)
            return otherDate != ownDate ? otherDate < ownDate : other.pid < own.pid
        }
    }

    /// 在正式位置的副本不被临时位置的旧实例挡住：用户把 DMG 里的 App 拖进「应用程序」后直接打开，
    /// 应该是旧的临时实例退出、新副本接手；有更早的正式位置实例时仍按原规则让位。
    nonisolated static func decide(own: Candidate, others: [Candidate]) -> Decision {
        let earlier = others.filter { shouldYield(own: own, others: [$0]) }
        guard !earlier.isEmpty else { return .proceed }
        guard !own.isTemporary, earlier.allSatisfy(\.isTemporary) else { return .yield }
        return .quitOthersThenProceed(earlier)
    }

    /// 对方正常退出时会先把风扇交还 macOS，最长要等 quitHandBackTimeout，这里再留余量。
    static let quitWaitTimeout: TimeInterval = FanController.quitHandBackTimeout + 6

    private nonisolated static func candidate(_ app: NSRunningApplication) -> Candidate {
        var temporary = false
        if let url = app.bundleURL {
            let readOnly = (try? url.resourceValues(forKeys: [.volumeIsReadOnlyKey]))?.volumeIsReadOnly ?? false
            temporary = FanServiceManager.isTemporaryLocation(path: url.path, volumeIsReadOnly: readOnly)
        }
        return Candidate(pid: app.processIdentifier, launchDate: app.launchDate, isTemporary: temporary)
    }

    /// 启动最早处调用：返回 true 表示已通知现有实例打开设置，调用方立即退出。
    /// 在决定继续启动之前不碰风扇、不注册服务、不改偏好。
    static func yieldToRunningInstance() -> Bool {
        guard let bundleID = Bundle.main.bundleIdentifier else { return false }
        let current = NSRunningApplication.current
        let own = candidate(current)
        func runningOthers() -> [NSRunningApplication] {
            NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
                .filter { !$0.isTerminated && $0.processIdentifier != current.processIdentifier }
        }
        var decision = decide(own: own, others: runningOthers().map(candidate))
        if case .quitOthersThenProceed(let targets) = decision {
            let pids = Set(targets.map(\.pid))
            let apps = runningOthers().filter { pids.contains($0.processIdentifier) }
            apps.forEach { _ = $0.terminate() }
            // 走对方的正常退出流程；等不到就按原规则让位，绝不让两个实例同时控制风扇
            let deadline = Date(timeIntervalSinceNow: quitWaitTimeout)
            while Date() < deadline, apps.contains(where: { !$0.isTerminated }) {
                RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.1))
            }
            decision = decide(own: own, others: runningOthers().map(candidate))
            if case .quitOthersThenProceed = decision { decision = .yield }
        }
        guard decision == .yield else { return false }
        DistributedNotificationCenter.default().postNotificationName(
            openSettingsNotification, object: nil, userInfo: nil, deliverImmediately: true
        )
        // 给通知一点时间送出去再退出
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.2))
        return true
    }
}
