import Darwin
import Foundation

@main
enum FanitoHelperMain {
    @MainActor
    static func main() {
        let service = FanitoHelperService(recovery: .system, powerReady: false, protection: .live())

        // launchd 在升级和关机时发 SIGTERM，先交还系统策略再退出。
        signal(SIGTERM, SIG_IGN)
        signal(SIGINT, SIG_IGN)
        let term = DispatchSource.makeSignalSource(signal: SIGTERM)
        let interrupt = DispatchSource.makeSignalSource(signal: SIGINT)
        for source in [term, interrupt] {
            // 显式 @Sendable 让闭包保持 nonisolated，
            // 否则 libdispatch 在全局并发队列上跑它时会触发 executor 断言而崩溃，跳过交还。
            source.setEventHandler { @Sendable in
                exit(service.restoreForShutdown() ? EXIT_SUCCESS : EXIT_FAILURE)
            }
            source.resume()
        }
        let observer = SystemPowerObserver(name: FanitoService.helperBundleID) { event in
            switch event {
            case .willSleep:
                service.prepareForSleep()
            case .didWake:
                service.systemDidWake()
            }
        }
        let power = PowerMonitoring(observer: observer)
        service.recoverBeforeListening()
        power.start { service.setPowerReady($0) }
        withExtendedLifetime((power, term, interrupt)) {
            service.run()
        }
    }
}
