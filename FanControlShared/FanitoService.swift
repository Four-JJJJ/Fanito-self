import Foundation

/// App 与特权后台服务共用的标识。
nonisolated enum FanitoService {
    static let helperBundleID = "com.seaony.Fanito.helper"
    #if DEBUG
    private static let development = true
    #else
    private static let development = false
    #endif
    static let helperPlistName = "\(helperBundleID).plist"
    static let appBundleID = "com.seaony.Fanito"

    static func clientRequirement(teamID: String?) -> String? {
        requirement(identifier: appBundleID, teamID: teamID, development: development)
    }

    static func controlRequirement(teamID: String?) -> String? {
        requirement(identifier: helperBundleID, teamID: teamID, development: development)
    }

    // 1.3.1 和 1.4.0 的服务签名省略了 .helper。仅构建号查询和迁移交还接受旧标识。
    static func helperRequirement(teamID: String?) -> String? {
        guard let current = controlRequirement(teamID: teamID),
              let legacy = requirement(identifier: appBundleID, teamID: teamID, development: false) else { return nil }
        return "(\(current)) or (\(legacy))"
    }

    static func requirement(identifier: String, teamID: String?, development: Bool) -> String? {
        guard identifier == appBundleID || identifier == helperBundleID,
              let teamID, teamID.range(of: #"\A[A-Z0-9]{10}\z"#, options: .regularExpression) != nil else {
            return nil
        }
        let peer = "anchor apple generic and identifier \"\(identifier)\" and certificate leaf[subject.OU] = \"\(teamID)\""
        guard !development else { return peer }
        return peer + " and certificate 1[field.1.2.840.113635.100.6.2.6] exists"
            + " and certificate leaf[field.1.2.840.113635.100.6.1.13] exists"
            + " and !(entitlement[\"com.apple.security.get-task-allow\"] exists)"
    }
}

/// 后台服务写风扇的最坏耗时，两边共用，App 的回复超时不会短于服务自己的解锁重试。
nonisolated enum FanControlTiming {
    static let leaseTTL: TimeInterval = 10
    static let maximumSampleAge: TimeInterval = 15
    static let maximumFanCount = 8
    static let manualModeUnlockSettle: TimeInterval = 0.5
    static let manualModeUnlockDeadline: TimeInterval = 30
    /// `Ftst` 写入被拒时，直写模式键后要观察它稳定保持手动的时间；实测会在约 2 秒后被收回。
    static let directManualModeHold: TimeInterval = 3
    /// 每个风扇解锁前后的 SMC 读写余量。
    static let perFanIOAllowance: TimeInterval = 1
    /// 交还后等模式键读回「已退出手动」的最长时间。SMC 切换是异步的：
    /// 写 0 后立即读回仍是 1，实测约 0.5 秒变成 0、约 2 秒后变成 3（macOS 接管）。
    static let handBackConfirmDeadline: TimeInterval = 3
    /// 一次交还的最坏耗时：等模式键一轮、再写一次 0 再等一轮、等 Ftst 读回 0 一轮，加上读写余量。
    static let handBackWorstCase: TimeInterval = handBackConfirmDeadline * 3 + manualModeUnlockSettle + perFanIOAllowance

    /// 风扇是依次解锁的，所以每个风扇都可能用满一次解锁时间；解锁失败后服务还要整机回滚交还一次才回复。
    static func writeReplyTimeout(fanCount: Int, base: TimeInterval) -> TimeInterval {
        let fans = min(max(fanCount, 1), maximumFanCount)
        let perFan = manualModeUnlockSettle + manualModeUnlockDeadline + directManualModeHold + perFanIOAllowance
        return base + Double(fans) * perFan + handBackConfirmDeadline + handBackWorstCase
    }
}

/// 服务进程启动时所属 App 的构建号。
nonisolated enum HelperLaunchBuild {
    /// 服务位于 Fanito.app/Contents/Library/LaunchServices/，自己没有 Info.plist，
    /// 所以读外层 App 的 CFBundleVersion。进程启动时读一次，之后读到的可能是被替换后的包。
    static func read(executableURL: URL) -> String {
        let contents = executableURL.resolvingSymlinksInPath()
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        guard contents.lastPathComponent == "Contents",
              let info = NSDictionary(contentsOf: contents.appendingPathComponent("Info.plist")),
              let build = info["CFBundleVersion"] as? String else { return "unknown" }
        return sanitized(build)
    }

    /// 只允许短版本号离开服务进程。
    static func sanitized(_ build: String) -> String {
        build.range(of: #"^[A-Za-z0-9._+-]{1,40}$"#, options: .regularExpression) == nil ? "unknown" : build
    }
}
