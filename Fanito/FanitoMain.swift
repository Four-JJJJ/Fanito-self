import AppKit

@main
enum FanitoMain {
    static func main() {
        // 命令行导出：不起界面、不建风扇控制器、不连控制服务，写完报告就退出（App 打不开时的出口）
        let arguments = CommandLine.arguments
        if let flag = arguments.firstIndex(of: "--export-sensor-fixture") {
            exitAfterExportingFixture(to: arguments.dropFirst(flag + 1).first)
        }
        if let flag = arguments.firstIndex(of: "--export-diagnostics") {
            exitAfterExportingDiagnostics(to: arguments.dropFirst(flag + 1).first)
        }
        let app = NSApplication.shared
        // 单元测试只跑事件循环，不创建采样器、风扇控制器或菜单栏。
        let testing = ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
        // 已有另一个 Fanito 在运行：让它打开设置窗口，本进程在创建风扇控制器之前就退出
        if !testing, SingleInstance.yieldToRunningInstance() { exit(EXIT_SUCCESS) }
        let delegate = testing ? nil : FanitoAppDelegate()
        app.delegate = delegate
        withExtendedLifetime(delegate) { app.run() }
    }

    private static func exitAfterExportingFixture(to path: String?) -> Never {
        guard let path, !path.hasPrefix("--"), !path.isEmpty else {
            FileHandle.standardError.write(Data("Usage: Fanito --export-sensor-fixture <output path>\n".utf8))
            exit(EXIT_FAILURE)
        }
        do {
            let url = URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
            try SensorFixture.capture().write(to: url, options: .atomic)
            print("Sensor fixture written to \(url.path). Review it before sharing.")
            exit(EXIT_SUCCESS)
        } catch {
            FileHandle.standardError.write(Data("Could not export sensor fixture: \(error.localizedDescription)\n".utf8))
            exit(EXIT_FAILURE)
        }
    }

    private static func exitAfterExportingDiagnostics(to path: String?) -> Never {
        guard let path, !path.hasPrefix("--") else {
            FileHandle.standardError.write(Data("Usage: Fanito --export-diagnostics <output path>\n".utf8))
            exit(EXIT_FAILURE)
        }
        let url = URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
        do {
            try DiagnosticsReport.generateStandalone().write(to: url, atomically: true, encoding: .utf8)
            print("Diagnostics written to \(url.path)")
            exit(EXIT_SUCCESS)
        } catch {
            FileHandle.standardError.write(Data("Could not write \(url.path): \(error.localizedDescription)\n".utf8))
            exit(EXIT_FAILURE)
        }
    }
}
