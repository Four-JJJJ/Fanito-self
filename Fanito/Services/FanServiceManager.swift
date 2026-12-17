import AppKit
import Foundation
import os
import ServiceManagement

/// 后台服务在系统里的注册状态。
enum FanServiceRegistration: Equatable {
    case enabled
    case requiresApproval
    case notRegistered
    case unavailable
}

/// `FanController` 用到的服务注册能力；单独成协议是为了不碰真实系统服务也能测试控制流程。
@MainActor
protocol FanServiceControlling: AnyObject {
    @discardableResult func refresh() -> FanServiceRegistration
    func register() throws
    func openSettings()
    func needsReRegistration(runningBuild: String?) -> Bool
    func markCurrentBundleRegistered()
    func reRegister() async throws
    /// 当前 App 是否在 DMG（只读卷）或 App Translocation 这类临时位置。
    var runsFromTemporaryLocation: Bool { get }
}

/// 用 SMAppService 注册 / 注销随 App 打包的特权后台服务。
@MainActor
final class FanServiceManager: FanServiceControlling {
    private static let log = Logger(subsystem: FanitoService.appBundleID, category: "service-registration")
    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    private var service: SMAppService {
        SMAppService.daemon(plistName: FanitoService.helperPlistName)
    }

    private(set) var registration: FanServiceRegistration = .notRegistered

    var runsFromTemporaryLocation: Bool {
        let url = Bundle.main.bundleURL
        let readOnly = (try? url.resourceValues(forKeys: [.volumeIsReadOnlyKey]))?.volumeIsReadOnly ?? false
        return Self.isTemporaryLocation(path: url.path, volumeIsReadOnly: readOnly)
    }

    /// App Translocation 的路径每次启动都不同，DMG 是只读卷且随时会推出；
    /// 从这里注册服务会让每次启动都注销重注册，把正在控制的风扇交还。
    /// 外置盘上可写的「应用程序」文件夹照常允许，所以不按 /Volumes 前缀判断。
    nonisolated static func isTemporaryLocation(path: String, volumeIsReadOnly: Bool) -> Bool {
        path.contains("/AppTranslocation/") || volumeIsReadOnly
    }

    /// 重新读取系统里的注册状态。
    /// SMAppService 状态的英文名，日志和诊断报告共用。
    nonisolated static func statusName(_ status: SMAppService.Status) -> String {
        switch status {
        case .enabled: "enabled"
        case .requiresApproval: "requiresApproval"
        case .notRegistered: "notRegistered"
        case .notFound: "notFound"
        @unknown default: "unknown"
        }
    }

    @discardableResult
    func refresh() -> FanServiceRegistration {
        let previous = registration
        defer {
            if registration != previous {
                Self.log.notice("Service status changed: \(String(describing: previous), privacy: .public) -> \(String(describing: self.registration), privacy: .public)")
            }
        }
        switch service.status {
        case .enabled: registration = .enabled
        case .requiresApproval: registration = .requiresApproval
        case .notRegistered, .notFound: registration = .notRegistered
        @unknown default: registration = .unavailable
        }
        return registration
    }

    func register() throws {
        defer { refresh() }
        do {
            try service.register()
            Self.log.notice("SMAppService register succeeded: status=\(Self.statusName(self.service.status), privacy: .public)")
        } catch {
            let nsError = error as NSError
            Self.log.error("SMAppService register failed: domain=\(nsError.domain, privacy: .public) code=\(nsError.code) status=\(Self.statusName(self.service.status), privacy: .public) message=\(nsError.localizedDescription, privacy: .private)")
            throw error
        }
    }

    func unregister() async throws {
        defer { refresh() }
        do {
            try await service.unregister()
            Self.log.notice("SMAppService unregister succeeded")
        } catch {
            let nsError = error as NSError
            Self.log.error("SMAppService unregister failed: domain=\(nsError.domain, privacy: .public) code=\(nsError.code) message=\(nsError.localizedDescription, privacy: .private)")
            throw error
        }
    }

    /// 打开系统设置里的「登录项」页。
    func openSettings() {
        SMAppService.openSystemSettingsLoginItems()
    }

    // MARK: 更新后重新注册

    private static let registeredPathKey = "fan.service.registeredPath"
    private static let registeredBuildKey = "fan.service.registeredBuild"

    /// 当前 App 的构建号。
    static var currentBuild: String {
        HelperLaunchBuild.sanitized(Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "")
    }

    /// App 被覆盖更新或换了位置后，旧版服务进程还在跑，要重新注册一次才会换成新版。
    /// `runningBuild` 是服务自己报的构建号。
    func needsReRegistration(runningBuild: String?) -> Bool {
        // 服务读不到构建号时报 "unknown"，没有可比的信息，不据此重装
        if let runningBuild, runningBuild != "unknown", runningBuild != Self.currentBuild { return true }
        guard let savedPath = defaults.string(forKey: Self.registeredPathKey) else { return false }
        if savedPath != Bundle.main.bundlePath { return true }
        // 只有连接被拒、拿不到回复时才查注册记录。旧版只存路径，也要能恢复一次。
        return runningBuild == nil && defaults.string(forKey: Self.registeredBuildKey) != Self.currentBuild
    }

    /// 记下当前这份 App 已经对应了正在跑的服务。
    func markCurrentBundleRegistered() {
        defaults.set(Bundle.main.bundlePath, forKey: Self.registeredPathKey)
        defaults.set(Self.currentBuild, forKey: Self.registeredBuildKey)
    }

    /// 注销再注册。launchd 要稍等片刻才会清掉旧的提交，之后才能用同一个标签重新注册。
    func reRegister() async throws {
        try await unregister()
        for attempt in 0..<3 {
            do {
                try register()
                markCurrentBundleRegistered()
                return
            } catch {
                guard attempt < 2 else { throw error }
                try await Task.sleep(for: .milliseconds(500))
            }
        }
    }
}
