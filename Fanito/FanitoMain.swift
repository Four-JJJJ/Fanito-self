import AppKit

@main
enum FanitoMain {
    static func main() {
        let app = NSApplication.shared
        // 单元测试只跑事件循环，不创建采样器、风扇控制器或菜单栏。
        let testing = ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
        let delegate = testing ? nil : FanitoAppDelegate()
        app.delegate = delegate
        withExtendedLifetime(delegate) { app.run() }
    }
}
