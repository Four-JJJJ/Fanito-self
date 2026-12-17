import Foundation

/// 注册成功仅表示服务可以连接。写入资格还要绑定当前连接的握手结果。
@MainActor
final class ServiceLifecycle {
    private(set) var registration: FanServiceRegistration = .unavailable
    private(set) var verifiedSession: ControlReceipt?
    private(set) var connectionGeneration: UInt64?
    private(set) var migrationAttempted = false
    private var pendingMigrationRelease = false
    private(set) var lastHelperBuildResult: String?
    private(set) var lastHelperBuildQueryAt: Date?
    private(set) var verifying = false
    private let helper: FanHelperControlling
    private let manager: FanServiceControlling
    let launchIntentDeadline: TimeInterval

    init(helper: FanHelperControlling, manager: FanServiceControlling, now: TimeInterval) {
        self.helper = helper
        self.manager = manager
        launchIntentDeadline = now + 30
    }

    var canWrite: Bool {
        registration == .enabled && verifiedSession != nil && connectionGeneration == helper.connectionGeneration
    }

    func revoke() {
        verifiedSession = nil
        connectionGeneration = nil
    }

    @discardableResult
    func refresh() -> FanServiceRegistration {
        registration = manager.refresh()
        if registration != .enabled { revoke() }
        return registration
    }

    func verify() async throws -> ControlReceipt? {
        guard !verifying, refresh() == .enabled else { return nil }
        verifying = true
        defer { verifying = false }
        revoke()
        let generation = helper.connectionGeneration
        var build: String?
        var failure: Error?
        do { build = try await helper.runningBuild() } catch { failure = error }
        lastHelperBuildResult = FanController.describeBuildQuery(build: build, failure: failure)
        lastHelperBuildQueryAt = Date()
        guard refresh() == .enabled else { return nil }
        // 升级后旧服务进程还在、或服务登记在别的副本上，连接会以中断、失效或签名不符（4102）被拒。
        // 按「被拒」这一类查注册记录，不逐个列错误码，换个码就会漏；超时不算，可能只是一时卡住。
        let rejected = (failure as? HelperClientError).map { $0.isConnectionFailure && !$0.isTimeout } ?? false
        if !migrationAttempted, !manager.runsFromTemporaryLocation, failure == nil || rejected,
           manager.needsReRegistration(runningBuild: build) {
            try await replaceService(build: build, generation: generation)
            return nil
        }
        if let failure { throw failure }
        guard let build, build != "unknown", build == FanServiceManager.currentBuild,
              generation == helper.connectionGeneration else { throw incompatible }
        let receipt = try await helper.verifySession()
        guard refresh() == .enabled else { return nil }
        guard receipt.version == ControlRequest.currentVersion, receipt.build == build, receipt.lease != nil,
              receipt.rejection == nil, receipt.failure == nil,
              generation == helper.connectionGeneration else { throw incompatible }
        connectionGeneration = generation
        verifiedSession = receipt
        if !manager.runsFromTemporaryLocation { manager.markCurrentBundleRegistered() }
        return receipt
    }

    func reinstall() async throws {
        guard !verifying, refresh() == .enabled else { return }
        verifying = true
        defer { verifying = false }
        revoke()
        let generation = helper.connectionGeneration
        let build: String?
        do {
            build = try await helper.runningBuild()
        } catch let error as HelperClientError where error.isConnectionFailure && !pendingMigrationRelease {
            // 完全无法通信时允许用户主动修复。已有未确认的迁移交还不能借此绕过。
            build = nil
        }
        try await replaceService(build: build, generation: generation)
    }

    private func replaceService(build: String?, generation: UInt64) async throws {
        if build != nil {
            guard generation == helper.connectionGeneration else { throw incompatible }
            pendingMigrationRelease = true
            try await helper.restoreBeforeMigration()
            pendingMigrationRelease = false
        }
        guard !pendingMigrationRelease else { throw incompatible }
        guard refresh() == .enabled else { return }
        migrationAttempted = true
        try await manager.reRegister()
    }

    private var incompatible: HelperClientError {
        HelperClientError(message: FanitoLocalization.string("The fan control service version does not match Fanito."))
    }
}
