import AppKit
import Foundation
import os

/// 记录 App 的启动与退出，并通过「运行中」标记发现上次的异常退出（崩溃、被强杀、断电）。
enum AppLifecycleLog {
    private static let log = Logger(subsystem: FanitoService.appBundleID, category: "lifecycle")
    nonisolated static let runningKey = "diagnostics.appRunning"

    /// 本次启动时上次是否异常退出；nil 表示没有上次的记录（首次运行）。
    private(set) static var previousExitWasUnexpected: Bool?

    static func recordLaunch(defaults: UserDefaults = .standard, info: [String: Any]? = Bundle.main.infoDictionary) {
        let version = info?["CFBundleShortVersionString"] as? String ?? "?"
        let build = info?["CFBundleVersion"] as? String ?? "?"
        log.notice("App launched: version=\(version, privacy: .public) build=\(build, privacy: .public) pid=\(getpid())")
        previousExitWasUnexpected = defaults.object(forKey: runningKey) == nil ? nil : defaults.bool(forKey: runningKey)
        if previousExitWasUnexpected == true {
            // 标记没清掉说明上次没走正常退出流程
            log.error("previous exit was unexpected (crash, force quit or power loss)")
        }
        defaults.set(true, forKey: runningKey)
    }

    static func recordNormalExit(defaults: UserDefaults = .standard) {
        defaults.set(false, forKey: runningKey)
        log.notice("App terminating normally")
    }

    static var previousExitDescription: String {
        switch previousExitWasUnexpected {
        case .some(true): "unexpected (crash, force quit or power loss)"
        case .some(false): "normal"
        case .none: "no record (first launch)"
        }
    }

    /// 只读查询当前持久化的「运行中」标记，不修改它；nil 表示没有记录。供命令行导出用。
    nonisolated static func storedRunningMarker(defaults: UserDefaults = .standard) -> Bool? {
        defaults.object(forKey: runningKey) == nil ? nil : defaults.bool(forKey: runningKey)
    }

    /// 命令行导出时的上次退出描述：标记为 true 时要看是否真有实例在跑，在跑就不能算异常退出。
    nonisolated static func standaloneExitDescription(marker: Bool?, otherInstanceRunning: Bool) -> String {
        switch marker {
        case .some(true):
            otherInstanceRunning
                ? "app is running now (marker is set by the running instance)"
                : "unexpected (crash, force quit or power loss)"
        case .some(false): "normal"
        case .none: "no record (first launch)"
        }
    }

    /// 是否有其他同 bundle id 的实例在运行（排除自己）。
    nonisolated static func otherInstanceRunning() -> Bool {
        let own = ProcessInfo.processInfo.processIdentifier
        return NSRunningApplication.runningApplications(withBundleIdentifier: FanitoService.appBundleID)
            .contains { $0.processIdentifier != own && !$0.isTerminated }
    }
}
