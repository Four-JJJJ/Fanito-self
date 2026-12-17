import Combine
import AppKit
import Foundation
import os
import Sparkle

@MainActor
private final class UpdateWindowLevelCoordinator: NSObject, SPUStandardUserDriverDelegate {
    private weak var obscuringWindow: NSWindow?
    private var originalLevel: NSWindow.Level?

    func standardUserDriverWillShowModalAlert() {
        guard let window = NSApp.keyWindow,
              window.level > .modalPanel
        else {
            return
        }

        obscuringWindow = window
        originalLevel = window.level
        window.level = .normal
    }

    func standardUserDriverDidShowModalAlert() {
        if let obscuringWindow, let originalLevel {
            obscuringWindow.level = originalLevel
        }
        obscuringWindow = nil
        originalLevel = nil
    }
}

/// 自动下载可能在下一次普通退出时直接替换程序，此时也必须等服务交还。
@MainActor
final class UpdateResultDelegate: NSObject, SPUUpdaterDelegate {
    private static let log = Logger(subsystem: FanitoService.appBundleID, category: "update")
    var onResult: ((String?) -> Void)?
    private(set) var requiresConfirmation = false

    // 随后的检查即使失败，已就绪的安装器仍可能在本次退出时替换应用。
    func installationPrepared() {
        requiresConfirmation = true
    }

    func updater(_ updater: SPUUpdater, willInstallUpdate item: SUAppcastItem) {
        installationPrepared()
    }

    func updater(_ updater: SPUUpdater, willInstallUpdateOnQuit item: SUAppcastItem,
                 immediateInstallationBlock immediateInstallHandler: @escaping () -> Void) -> Bool {
        installationPrepared()
        return false
    }

    func updater(_ updater: SPUUpdater, didAbortWithError error: Error) {
        let nsError = error as NSError
        Self.log.error("Update check failed: domain=\(nsError.domain, privacy: .public) code=\(nsError.code) message=\(nsError.localizedDescription, privacy: .private)")
    }

    func updater(_ updater: SPUUpdater, didFindValidUpdate item: SUAppcastItem) {
        onResult?(item.displayVersionString)
    }

    func updaterDidNotFindUpdate(_ updater: SPUUpdater) {
        onResult?(nil)
    }

    // 用户在更新窗口点了「跳过此版本」，面板不再提示它
    func updater(
        _ updater: SPUUpdater,
        userDidMake choice: SPUUserUpdateChoice,
        forUpdate updateItem: SUAppcastItem,
        state: SPUUserUpdateState
    ) {
        if choice == .skip { onResult?(nil) }
    }
}

@MainActor
final class UpdateController: ObservableObject {
    @Published private(set) var canCheckForUpdates = false
    /// 有新版本时是它的版本号，面板标题栏据此显示「有新版本」；存起来，重启后不丢
    @Published private(set) var availableVersion: String? {
        didSet { UserDefaults.standard.set(availableVersion, forKey: PreferenceKey.availableUpdateVersion) }
    }
    @Published private(set) var automaticallyChecksForUpdates = false
    @Published private(set) var automaticallyDownloadsUpdates = false
    @Published private(set) var allowsAutomaticUpdates = false

    let configurationError: String?

    private let userDriverDelegate = UpdateWindowLevelCoordinator()
    private let resultDelegate = UpdateResultDelegate()
    var requiresConfirmedRelease: Bool { resultDelegate.requiresConfirmation }
    private let updaterController: SPUStandardUpdaterController?
    private var observations: Set<AnyCancellable> = []

    init(bundle: Bundle = .main) {
        let feed = bundle.object(forInfoDictionaryKey: "SUFeedURL") as? String
        let publicKey = bundle.object(forInfoDictionaryKey: "SUPublicEDKey") as? String

        guard let feed, URL(string: feed) != nil else {
            configurationError = "The update feed is not configured for this build."
            updaterController = nil
            return
        }
        guard let publicKey,
            let decodedKey = Data(base64Encoded: publicKey),
            decodedKey.count == 32
        else {
            configurationError = "The Sparkle public key is not configured for this build."
            updaterController = nil
            return
        }

        let controller = SPUStandardUpdaterController(
            startingUpdater: true,
            updaterDelegate: resultDelegate,
            userDriverDelegate: userDriverDelegate
        )
        let updater = controller.updater
        configurationError = nil
        updaterController = controller
        canCheckForUpdates = updater.canCheckForUpdates
        automaticallyChecksForUpdates = updater.automaticallyChecksForUpdates
        automaticallyDownloadsUpdates = updater.automaticallyDownloadsUpdates
        allowsAutomaticUpdates = updater.allowsAutomaticUpdates
        // 已经装上存下的版本或更新的版本，就不再提示
        let current = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
        let stored = UserDefaults.standard.string(forKey: PreferenceKey.availableUpdateVersion)
        availableVersion = Self.pendingVersion(stored, installed: current)
        resultDelegate.onResult = { [weak self] in self?.availableVersion = $0 }

        updater.publisher(for: \.canCheckForUpdates)
            .receive(on: RunLoop.main)
            .sink { [weak self] in self?.canCheckForUpdates = $0 }
            .store(in: &observations)
        updater.publisher(for: \.automaticallyChecksForUpdates)
            .receive(on: RunLoop.main)
            .sink { [weak self] in self?.automaticallyChecksForUpdates = $0 }
            .store(in: &observations)
        updater.publisher(for: \.automaticallyDownloadsUpdates)
            .receive(on: RunLoop.main)
            .sink { [weak self] in self?.automaticallyDownloadsUpdates = $0 }
            .store(in: &observations)
        updater.publisher(for: \.allowsAutomaticUpdates)
            .receive(on: RunLoop.main)
            .sink { [weak self] in self?.allowsAutomaticUpdates = $0 }
            .store(in: &observations)
    }

    static func pendingVersion(_ stored: String?, installed: String) -> String? {
        guard let stored else { return nil }
        return SUStandardVersionComparator.default.compareVersion(stored, toVersion: installed) == .orderedDescending
            ? stored : nil
    }

    func checkForUpdates() {
        updaterController?.checkForUpdates(nil)
    }

    func setAutomaticallyChecksForUpdates(_ enabled: Bool) {
        updaterController?.updater.automaticallyChecksForUpdates = enabled
    }

    func setAutomaticallyDownloadsUpdates(_ enabled: Bool) {
        updaterController?.updater.automaticallyDownloadsUpdates = enabled
    }
}
