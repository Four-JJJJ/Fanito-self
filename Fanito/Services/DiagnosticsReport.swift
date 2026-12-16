import Darwin
import Foundation
import IOKit
import Security
import ServiceManagement
import UserNotifications

/// 「导出日志」的报告：给开发者看的纯文本，分节、标签固定用英文。
/// 全程只读：不写 SMC，不调用任何会改变风扇或服务状态的方法。
enum DiagnosticsReport {
    private nonisolated static let unavailable = "unavailable"
    nonisolated static let formatVersion = 2
    private nonisolated static let notInCommandLine = "not available in command-line export"

    /// 主线程取界面状态，随后在后台读传感器和日志，不卡住界面。
    @MainActor
    static func generate(monitor: SystemMonitor, fanController: FanController) async -> String {
        let snapshot = monitor.snapshot
        let notifications = await notificationStatus()
        let basics = basicsSection(snapshot: snapshot, notifications: notifications)
        let readings = readingsSection(snapshot: snapshot)
        let control = controlSection(fanController)
        let installation = await Task.detached { installationSection() }.value
        let hardware = await Task.detached { hardwareSection() }.value
        let sensors = await Task.detached { sensorsSections() }.value
        let crashes = await Task.detached { crashSection() }.value
        let logs = await Task.detached { logSection() }.value
        return assemble([basics, installation, hardware, readings, sensors.raw, sensors.evidence, control,
                         preferencesSection(), crashes, logs])
    }

    /// 命令行导出（App 打不开时用）：不依赖界面对象，运行时才有的两节写明不可用。
    @MainActor
    static func generateStandalone() -> String {
        let sensors = sensorsSections()
        return assemble([
            basicsSection(snapshot: nil, notifications: notInCommandLine), installationSection(), hardwareSection(),
            section("Current readings", [notInCommandLine]), sensors.raw, sensors.evidence,
            standaloneControlSection(), preferencesSection(), crashSection(), logSection()
        ])
    }

    private nonisolated static func assemble(_ sections: [String]) -> String {
        redact(sections.joined(separator: "\n\n") + "\n")
    }

    // MARK: - 隐私打码

    /// 家目录换成 ~、路径里的用户短名换成 <user>。报告会被贴到公开 issue，整份文本出口统一过一遍。
    /// 裸用户名只在作为路径组成部分时替换，免得把正文里的普通单词（fan、test、max）也替换掉。
    nonisolated static func redact(
        _ text: String, homes: [String] = realHomeDirectories(), user: String = NSUserName()
    ) -> String {
        // 开发者的用户名可能恰好出现在标识符里（com.<名>.Fanito），先换成占位符，打码后再还原，免得标识符被改坏
        let identifiers = [FanitoService.helperBundleID, FanitoService.appBundleID]
        var result = text
        for (index, identifier) in identifiers.enumerated() {
            result = result.replacingOccurrences(of: identifier, with: "\u{1}\(index)\u{1}")
        }
        // 文件系统默认不区分大小写，路径里的写法可能和账户记录不一致
        for home in homes where home.count > 1 {
            let pattern = NSRegularExpression.escapedPattern(for: home) + "(?![A-Za-z0-9_])"
            result = result.replacingOccurrences(of: pattern, with: "~", options: [.regularExpression, .caseInsensitive])
        }
        if !user.isEmpty {
            // 只替换作为路径组成部分的用户名；短名（fan、test）出现在正文里不能误伤
            let pattern = "(?<=/)" + NSRegularExpression.escapedPattern(for: user) + "(?=/|\\s|\"|'|$)"
            result = result.replacingOccurrences(
                of: pattern, with: "<user>", options: [.regularExpression, .caseInsensitive]
            )
        }
        for (index, identifier) in identifiers.enumerated() {
            result = result.replacingOccurrences(of: "\u{1}\(index)\u{1}", with: identifier)
        }
        return result
    }

    nonisolated static func realHomeDirectories() -> [String] {
        var homes = [NSHomeDirectory()]
        if let entry = getpwuid(getuid()), let directory = entry.pointee.pw_dir {
            let real = String(cString: directory)
            if !homes.contains(real) { homes.append(real) }
        }
        return homes
    }

    // MARK: - 格式化

    private nonisolated static func section(_ title: String, _ lines: [String]) -> String {
        (["=== \(title) ==="] + lines).joined(separator: "\n")
    }

    private nonisolated static func number(_ value: Double?, _ unit: String = "", digits: Int = 1) -> String {
        guard let value, value.isFinite else { return unavailable }
        return String(format: "%.\(digits)f", value) + unit
    }

    private nonisolated static func text<T>(_ value: T?) -> String {
        value.map { "\($0)" } ?? unavailable
    }

    private nonisolated static func duration(_ seconds: TimeInterval) -> String {
        let total = Int(seconds)
        return "\(total / 86_400)d \(total % 86_400 / 3_600)h \(total % 3_600 / 60)m"
    }

    // MARK: - 基本信息

    @MainActor
    private static func basicsSection(snapshot: SystemSnapshot?, notifications: String) -> String {
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? "?"
        let build = info?["CFBundleVersion"] as? String ?? "?"
        let formatter = ISO8601DateFormatter()
        formatter.timeZone = .current
        var lines = [
            "Report format: \(formatVersion)",
            "Fanito: \(version) (\(build))",
            "Bundle ID: \(Bundle.main.bundleIdentifier ?? "?")",
            "macOS: \(FanitoSystemInfo.versionNumber) (\(FanitoSystemInfo.buildNumber))",
            "Generated: \(formatter.string(from: Date()))",
            "System uptime: \(duration(ProcessInfo.processInfo.systemUptime))",
            "App language: \(FanitoLocalization.currentLanguage.rawValue)",
            "Mounted volumes: \(SystemSampler.mountedVolumeCount())",
            "Previous exit: \(snapshot == nil ? standaloneExit() : AppLifecycleLog.previousExitDescription)",
            "Admin group member: \(adminMembership())",
            "Notifications: \(notifications)"
        ]
        if let snapshot {
            lines.append("CPU usage: \(number(snapshot.cpu.total, "%", digits: 0))")
            lines.append("Memory usage: \(number(snapshot.memory.usedPercent, "%", digits: 0))")
        } else {
            lines.append("Mode: command-line export")
        }
        return section("General", lines)
    }

    /// 命令行导出读持久化标记（本进程没调过 recordLaunch，内存里的结果永远是 nil）。
    private nonisolated static func standaloneExit() -> String {
        AppLifecycleLog.standaloneExitDescription(
            marker: AppLifecycleLog.storedRunningMarker(), otherInstanceRunning: AppLifecycleLog.otherInstanceRunning()
        )
    }

    /// 非管理员账户可能读不到 root 服务的日志，报告里注明。
    private nonisolated static func adminMembership() -> String {
        guard let group = getgrnam("admin") else { return unavailable }
        var groups = [Int32](repeating: 0, count: 64)
        var count = Int32(groups.count)
        guard getgrouplist(NSUserName(), Int32(getgid()), &groups, &count) >= 0 else { return unavailable }
        let isAdmin = groups.prefix(Int(count)).contains(Int32(bitPattern: group.pointee.gr_gid))
        return isAdmin ? "yes" : "no (logs of the root helper may be unreadable)"
    }

    @MainActor
    private static func notificationStatus() async -> String {
        let settings = await UNUserNotificationCenter.current().notificationSettings()
        let authorization: String = switch settings.authorizationStatus {
        case .notDetermined: "notDetermined"
        case .denied: "denied"
        case .authorized: "authorized"
        case .provisional: "provisional"
        case .ephemeral: "ephemeral"
        @unknown default: "unknown"
        }
        func setting(_ value: UNNotificationSetting) -> String {
            switch value {
            case .enabled: "on"
            case .disabled: "off"
            case .notSupported: "n/a"
            @unknown default: "unknown"
            }
        }
        return "\(authorization) (alert \(setting(settings.alertSetting)), sound \(setting(settings.soundSetting)))"
    }

    // MARK: - 安装与完整性

    nonisolated enum BundleLocation: Equatable {
        case applications, userApplications, translocated, mountedVolume, other
    }

    /// 只分类、不暴露路径里的用户名。
    nonisolated static func classifyBundleLocation(_ path: String, home: String = NSHomeDirectory()) -> BundleLocation {
        if path.contains("/AppTranslocation/") { return .translocated }
        if path.hasPrefix("/Applications/") { return .applications }
        if path.hasPrefix(home + "/Applications/") { return .userApplications }
        if path.hasPrefix("/Volumes/") { return .mountedVolume }
        return .other
    }

    private nonisolated static func installationSection() -> String {
        let bundleURL = Bundle.main.bundleURL
        let location: String = switch classifyBundleLocation(bundleURL.path) {
        case .applications: "/Applications"
        case .userApplications: "~/Applications"
        case .translocated: "App Translocation (running from a quarantined location; move the app to /Applications)"
        case .mountedVolume: "mounted volume (possibly a disk image; copy the app to /Applications)"
        case .other: "other location"
        }
        var lines = ["App location: \(location)"]
        let helper = bundleURL.appendingPathComponent("Contents/Library/LaunchServices/\(FanitoService.helperBundleID)")
        let plist = bundleURL.appendingPathComponent("Contents/Library/LaunchDaemons/\(FanitoService.helperPlistName)")
        let fileManager = FileManager.default
        lines.append("Bundled helper executable: \(fileManager.isExecutableFile(atPath: helper.path) ? "present" : "MISSING")")
        lines.append("Bundled helper launchd plist: \(fileManager.fileExists(atPath: plist.path) ? "present" : "MISSING")")
        lines.append("App code signature: \(signatureStatus(bundleURL))")
        if fileManager.fileExists(atPath: helper.path) {
            lines.append("Helper code signature: \(signatureStatus(helper))")
        }
        lines.append("Quarantine attribute on app: \(getxattr(bundleURL.path, "com.apple.quarantine", nil, 0, 0, 0) >= 0 ? "present" : "absent")")
        return section("Installation", lines)
    }

    private nonisolated static func signatureStatus(_ url: URL) -> String {
        var code: SecStaticCode?
        guard SecStaticCodeCreateWithPath(url as CFURL, [], &code) == errSecSuccess, let code else {
            return "cannot create code object"
        }
        let check = SecStaticCodeCheckValidity(code, SecCSFlags(rawValue: kSecCSCheckAllArchitectures), nil)
        var result = check == errSecSuccess
            ? "valid"
            : "INVALID (\(check): \(SecCopyErrorMessageString(check, nil) as String? ?? "?"))"
        var info: CFDictionary?
        if SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
           let info = info as? [String: Any] {
            let team = info[kSecCodeInfoTeamIdentifier as String] as? String
            let flags = (info[kSecCodeInfoFlags as String] as? UInt32) ?? 0
            result += ", team \(team ?? "none")" + (flags & 0x2 != 0 ? ", ad-hoc" : "")
        }
        return result
    }

    // MARK: - 硬件

    private nonisolated static func sysctlString(_ name: String) -> String? {
        var size = 0
        guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 0 else { return nil }
        var bytes = [CChar](repeating: 0, count: size)
        guard sysctlbyname(name, &bytes, &size, nil, 0) == 0 else { return nil }
        return String(cString: bytes)
    }

    private nonisolated static func sysctlInt(_ name: String) -> Int64? {
        var size = 0
        guard sysctlbyname(name, nil, &size, nil, 0) == 0 else { return nil }
        if size == 4 {
            var value: Int32 = 0
            return sysctlbyname(name, &value, &size, nil, 0) == 0 ? Int64(value) : nil
        }
        var value: Int64 = 0
        size = MemoryLayout<Int64>.size
        return sysctlbyname(name, &value, &size, nil, 0) == 0 ? value : nil
    }

    /// 设备树属性：字符串或 4 字节小端整数，其余给十六进制。
    private nonisolated static func deviceTreeValue(_ entry: io_registry_entry_t, _ key: String) -> String? {
        guard let property = IORegistryEntryCreateCFProperty(entry, key as CFString, kCFAllocatorDefault, 0)?
            .takeRetainedValue() else { return nil }
        // 本机实测 logical-cpu-id 是 CFNumber，不是 Data
        if let number = property as? NSNumber { return number.stringValue }
        guard let data = property as? Data else { return nil }
        if data.count == 4 {
            return String(data.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) })
        }
        let trimmed = data.prefix { $0 != 0 }
        if !trimmed.isEmpty, trimmed.allSatisfy({ $0 >= 0x20 && $0 < 0x7f }) {
            return String(decoding: trimmed, as: UTF8.self)
        }
        return "0x" + data.map { String(format: "%02x", $0) }.joined()
    }

    private nonisolated static func hardwareSection() -> String {
        var lines = [
            "Model: \(text(sysctlString("hw.model")))",
            "Chip: \(text(sysctlString("machdep.cpu.brand_string")))",
            "Compiled architecture: \(archName)",
            "Rosetta translated: \(sysctlInt("sysctl.proc_translated").map { $0 == 1 ? "yes" : "no" } ?? "no (key absent)")",
            "Physical memory: \(sysctlInt("hw.memsize").map { String(format: "%.1f GB", Double($0) / 1_073_741_824) } ?? unavailable)",
            "Logical CPUs: \(text(sysctlInt("hw.logicalcpu"))), physical: \(text(sysctlInt("hw.physicalcpu")))"
        ]
        let levels = Int(sysctlInt("hw.nperflevels") ?? 0)
        for level in 0..<levels {
            lines.append(
                "Perf level \(level): \(text(sysctlString("hw.perflevel\(level).name"))), "
                    + "logical=\(text(sysctlInt("hw.perflevel\(level).logicalcpu")))"
            )
        }

        let cpus = IORegistryEntryFromPath(kIOMainPortDefault, "IODeviceTree:/cpus")
        guard cpus != 0 else {
            lines.append("IODeviceTree:/cpus: \(unavailable)")
            return section("Hardware", lines)
        }
        defer { IOObjectRelease(cpus) }
        for key in ["e-core-count", "p-core-count", "m-core-count"] {
            if let value = deviceTreeValue(cpus, key) { lines.append("cpus.\(key): \(value)") }
        }
        var iterator: io_iterator_t = 0
        if IORegistryEntryGetChildIterator(cpus, "IODeviceTree", &iterator) == KERN_SUCCESS {
            defer { IOObjectRelease(iterator) }
            while case let child = IOIteratorNext(iterator), child != 0 {
                var name = [CChar](repeating: 0, count: 128)
                IORegistryEntryGetName(child, &name)
                let cluster = deviceTreeValue(child, "cluster-type") ?? unavailable
                let logical = deviceTreeValue(child, "logical-cpu-id").map { " logical-cpu-id=\($0)" } ?? ""
                lines.append("  \(String(cString: name)): cluster-type=\(cluster)\(logical)")
                IOObjectRelease(child)
            }
        }
        return section("Hardware", lines)
    }

    private nonisolated static var archName: String {
#if arch(arm64)
        "arm64"
#else
        "x86_64"
#endif
    }

    // MARK: - 当前读数

    @MainActor
    private static func readingsSection(snapshot: SystemSnapshot) -> String {
        let power = snapshot.power
        let drive = snapshot.driveHealth
        var lines: [String] = []
        let age = number(ProcessInfo.processInfo.systemUptime - snapshot.sampledAt, "s")
        lines.append("Snapshot age: \(age) (didSampleChip=\(snapshot.didSampleChip), didSampleSSD=\(snapshot.didSampleSSD))")
        lines.append("Host chip/model (app): \(snapshot.host.chip) / \(snapshot.host.model)")
        lines.append("CPU temperature: \(number(power.cpuTemperatureCelsius, " C")) (source: \(text(power.cpuTemperatureSource)))")
        lines.append("GPU temperature: \(number(power.gpuTemperatureCelsius, " C")) (source: \(text(power.gpuTemperatureSource)))")
        lines.append("SSD temperature: \(number(drive.temperatureCelsius, " C")) stale=\(drive.temperatureIsStale) (source: \(text(drive.temperatureSource)))")
        let percent = number(power.batteryPercent, "%", digits: 0)
        let batteryTemperature = number(power.batteryTemperatureCelsius, " C")
        lines.append("Battery: \(percent), temperature \(batteryTemperature), charging=\(power.isCharging), external power=\(power.isExternalPowerConnected)")
        lines.append("System load: \(number(power.systemLoadWatts, " W")) (source: \(text(power.systemLoadSource)))")
        lines.append("Adapter input: \(number(power.adapterInputWatts, " W"))")
        lines.append("Reported fan count (FNum): \(power.reportedFanCount)")
        lines.append("Fans read: \(power.fans.count)")
        lines.append("Ftst set: \(text(power.fanForceTestSet))")
        for fan in power.fans {
            let speed = number(fan.revolutionsPerMinute, " rpm", digits: 0)
            let range = "min \(number(fan.minimumRPM, digits: 0)), max \(number(fan.maximumRPM, digits: 0))"
            lines.append("  Fan \(fan.index) \"\(fan.name)\": \(speed), \(range), target \(number(fan.targetRPM, digits: 0)), manual \(text(fan.isManual))")
        }
        lines.append("Temperature sensors that fed the CPU/GPU averages this sample (\(power.temperatureSensors.count)):")
        for sensor in power.temperatureSensors {
            lines.append("  \(sensor.name): \(number(sensor.valueCelsius, " C"))")
        }
        return section("Current readings", lines)
    }

    // MARK: - 原始传感器

    private nonisolated static func sensorsSections() -> (raw: String, evidence: String) {
        var lines = ["-- HID temperature services (usage page 0xff00, usage 5) --"]
        let hid = FanitoHIDTemperatureServiceReadings()
        if hid.isEmpty { lines.append("none found") }
        for entry in hid {
            let celsius = (entry["celsius"] as? NSNumber)?.doubleValue
            let location = (entry["location"] as? String).map { " [location \($0)]" } ?? ""
            lines.append("\(entry["name"] as? String ?? "?"): \(number(celsius, " C", digits: 2))\(location)")
        }

        lines.append("")
        lines.append("-- SMC keys (T*, F*, P*, #KEY) --")
        let started = Date()
        let reader = SMCSensorReader()
        let enumeration = reader.enumerateKeys(include: { $0.first.map { "TFP".contains($0) } == true || $0 == "#KEY" })
        if let result = enumeration {
            lines.append("Total keys (#KEY): \(result.total), listed: \(result.keys.count), "
                + "elapsed: \(String(format: "%.2f", Date().timeIntervalSince(started)))s")
            lines.append(enumerationStatusLine(result))
            lines.append(contentsOf: formatKeys(result.keys))
        } else {
            lines.append("SMC unavailable: could not open AppleSMC or read #KEY")
        }
        let readings = hid.compactMap { entry in
            (entry["name"] as? String).map { (name: $0, celsius: (entry["celsius"] as? NSNumber)?.doubleValue) }
        }
        return (section("Raw sensors", lines), temperatureEvidenceSection(hid: readings))
    }

    // MARK: - 温度来源证据

    nonisolated static func enumerationStatusLine(_ result: SMCSensorReader.Enumeration) -> String {
        if result.isComplete { return "Enumeration: complete" }
        var line = "Enumeration: INCOMPLETE (\(result.indexFailures) of \(result.total) index reads failed"
        if let index = result.interruptedAt { line += ", connection lost at index \(index)" }
        if !result.failureReasons.isEmpty { line += "; " + result.failureReasons.joined(separator: ", ") }
        return line + "); the key list below may be missing keys"
    }

    /// 本代际的候选键逐个列出读到什么：缺键、读错误、超范围还是正常，用来定位「新机型读不到温度」。
    /// 只有固件明确返回「键不存在」才写 missing，通信故障一律写 read error。
    nonisolated static func candidateKeyLines(_ keys: [String], probes: [String: SMCSensorReader.KeyProbe]) -> [String] {
        keys.map { key in
            switch probes[key] {
            case .none:
                return "  \(key): not probed"
            case .missing:
                return "  \(key): missing (key not present in SMC)"
            case .readError(let reason):
                return "  \(key): read error (\(reason))"
            case .value(let dump):
                guard let value = dump.value else {
                    return "  \(key): undecoded (type \(dump.type), \(dump.bytes.count)B)"
                }
                let text = String(format: "%.2f C", value)
                return SensorLimits.temperature.contains(value) ? "  \(key): \(text)" : "  \(key): out of range (\(text))"
            }
        }
    }

    /// 由已有探测结果直接得出「会用哪个来源」，顺序和采样器一致：HID MTR → 本代键表 → PMU tdie。
    /// 不调用采样器的取值函数，只数已有的探测结果。
    nonisolated static func sourceConclusion(
        title: String, mtrCount: Int, table: (source: String, valid: Int, total: Int)?, tdieCount: Int?
    ) -> String {
        let choice: String
        if mtrCount > 0 {
            choice = "HID MTR (\(mtrCount) services with valid readings)"
        } else if let table, table.valid > 0 {
            choice = "\(table.source) (\(table.valid) of \(table.total) keys valid)"
        } else if let tdieCount, tdieCount > 0 {
            choice = "PMU tdie (\(tdieCount) services with valid readings)"
        } else {
            choice = "none"
        }
        return "\(title) would use: \(choice)"
    }

    /// 读得出有效温度（10–120 °C）的 HID 服务数：采样器会排除读不到或超范围的服务。
    nonisolated static func validHIDCount(_ hid: [(name: String, celsius: Double?)], matching: (String) -> Bool) -> Int {
        hid.filter { matching($0.name) && $0.celsius.map(SensorLimits.temperature.contains) == true }.count
    }

    private nonisolated static func temperatureEvidenceSection(hid: [(name: String, celsius: Double?)]) -> String {
        // 全表枚举中途断连会让共用读取器进入冷却，后面的逐键探测全部失败；这里单独建一个读取器
        let reader = SMCSensorReader()
        let hidNames = hid.map(\.name)
        func count(_ matches: (String) -> Bool) -> Int { hidNames.filter(matches).count }
        let isCPUMTR: (String) -> Bool = { $0.hasPrefix("pACC MTR Temp") || $0.hasPrefix("eACC MTR Temp") }
        let isGPUMTR: (String) -> Bool = { $0.hasPrefix("GPU MTR Temp") }
        let isTdie: (String) -> Bool = { $0.hasPrefix("PMU tdie") }
        let cpuMTR = count(isCPUMTR)
        let gpuMTR = count(isGPUMTR)
        let tdie = count(isTdie)
        // 结论只数读得出有效温度的服务，和采样器的取舍一致
        let validCPUMTR = validHIDCount(hid, matching: isCPUMTR)
        let validGPUMTR = validHIDCount(hid, matching: isGPUMTR)
        let validTdie = validHIDCount(hid, matching: isTdie)
        let brand = sysctlString("machdep.cpu.brand_string") ?? ""
        var lines = ["Chip: \(brand.isEmpty ? unavailable : brand)"]
        let generation = AppleChipSensors.generation(brand: brand)
        lines.append("Apple silicon generation: \(generation.map(String.init) ?? "n/a")")
        if let candidates = AppleChipSensors.smcKeys(brand: brand) {
            let source = AppleChipSensors.smcTableSource(brand: brand)
            for (title, keys, mtr, tdieCount) in [("CPU", candidates.cpu, validCPUMTR, validTdie as Int?), ("GPU", candidates.gpu, validGPUMTR, nil)] {
                lines.append("\(title) candidate SMC keys for this chip (\(keys.count)):")
                // 逐键直接只读探测，不依赖枚举结果
                let probes = Dictionary(keys.map { ($0, reader.probe(key: $0)) }, uniquingKeysWith: { first, _ in first })
                lines.append(contentsOf: candidateKeyLines(keys, probes: probes))
                let valid = validKeyCount(keys, probes: probes)
                lines.append(sourceConclusion(
                    title: title, mtrCount: mtr, table: (source, valid, keys.count), tdieCount: tdieCount
                ))
            }
        } else {
            lines.append("No candidate SMC key list for this chip (Intel Mac or a generation the app doesn't know)")
            if brand.hasPrefix("Apple") {
                lines.append(sourceConclusion(title: "CPU", mtrCount: validCPUMTR, table: nil, tdieCount: validTdie))
                lines.append(sourceConclusion(title: "GPU", mtrCount: validGPUMTR, table: nil, tdieCount: nil))
            } else {
                lines.append("CPU would use: Intel SMC keys (not probed here)")
            }
        }
        lines.append("HID services: total \(hidNames.count)")
        lines.append("  CPU MTR (pACC/eACC MTR Temp): \(cpuMTR)")
        lines.append("  GPU MTR (GPU MTR Temp): \(gpuMTR)")
        lines.append("  Other MTR: \(count { $0.contains("MTR") && !$0.hasPrefix("pACC MTR Temp") && !$0.hasPrefix("eACC MTR Temp") && !$0.hasPrefix("GPU MTR Temp") })")
        lines.append("  PMU tdie: \(tdie)")
        lines.append("  NAND: \(count { $0.hasPrefix("NAND") })")
        lines.append(contentsOf: batteryEvidence())
        return section("Temperature sources", lines)
    }

    /// 读到且在有效温度范围内的键数。
    nonisolated static func validKeyCount(_ keys: [String], probes: [String: SMCSensorReader.KeyProbe]) -> Int {
        keys.filter { key in
            if case .value(let dump) = probes[key], let value = dump.value { return SensorLimits.temperature.contains(value) }
            return false
        }.count
    }

    /// 取值顺序和采样器一致：先电池服务自己的 Temperature、BatteryData，再看电池包服务（macOS 27 上温度只在那里）。
    private nonisolated static func batteryEvidence() -> [String] {
        func presence(_ value: Any?) -> String { value == nil ? "absent" : "present" }
        func property(_ service: io_service_t, _ key: String) -> Any? {
            IORegistryEntryCreateCFProperty(service, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
        }
        var lines: [String] = []
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSmartBattery"))
        if service == 0 {
            lines.append("Battery IOKit service AppleSmartBattery: absent")
        } else {
            defer { IOObjectRelease(service) }
            let batteryData = property(service, "BatteryData") as? [String: Any]
            lines += [
                "Battery IOKit service AppleSmartBattery: present",
                "  Temperature: \(presence(property(service, "Temperature")))",
                "  BatteryData.Temperature: \(presence(batteryData?["Temperature"]))",
                "  PowerTelemetryData: \(presence(property(service, "PowerTelemetryData")))"
            ]
        }
        let pack = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSmartBatteryPack"))
        if pack == 0 {
            lines.append("Battery IOKit service AppleSmartBatteryPack: absent")
        } else {
            defer { IOObjectRelease(pack) }
            let packData = property(pack, "BatteryData") as? [String: Any]
            lines += [
                "Battery IOKit service AppleSmartBatteryPack: present",
                "  BatteryData.Temperature: \(presence(packData?["Temperature"]))"
            ]
        }
        return lines
    }

    nonisolated static func formatKeys(_ keys: [SMCSensorReader.KeyDump]) -> [String] {
        keys.sorted { $0.name < $1.name }.map { key in
            let hex = key.bytes.isEmpty ? "unreadable" : key.bytes.map { String(format: "%02x", $0) }.joined(separator: " ")
            let value = key.value.map { String(format: "%.3f", $0) } ?? "undecoded"
            return "\(key.name)  \(key.type)  \(key.bytes.count)B  \(value)  [\(hex)]"
        }
    }

    // MARK: - 风扇控制状态

    @MainActor
    private static func controlSection(_ controller: FanController) -> String {
        func modeName(_ mode: FanController.Mode) -> String {
            switch mode {
            case .automatic: return "automatic (handed to macOS)"
            case .manual: return "manual"
            case .preset(let id):
                let preset = controller.presets.first { $0.id == id }
                return "preset \(id.token) \"\(preset?.title ?? "?")\" curve sensor=\(controller.curve(for: id).sensor.rawValue)"
            }
        }
        let registration = FanServiceManager.statusName(SMAppService.daemon(plistName: FanitoService.helperPlistName).status)
        let queried = controller.lastHelperBuildQueryAt.map { ", queried \(number(Date().timeIntervalSince($0), "s", digits: 0)) ago" } ?? ""
        return section("Fan control", [
            "Service registration (SMAppService): \(registration)",
            "Service state (controller): \(controller.serviceState)",
            "Expected helper build: \(FanServiceManager.currentBuild)",
            "Running helper build: \(controller.lastHelperBuildResult ?? "not queried yet")\(queried)",
            "Helper label: \(FanitoService.helperBundleID)",
            "Requested mode: \(modeName(controller.mode))",
            "Active mode (hardware confirmed): \(modeName(controller.activeMode))",
            "Controlling: \(controller.isControlling), applying: \(controller.isApplying)",
            "Control temperature: \(number(controller.controlTemperature, " C"))",
            "Curve output: \(number(controller.curveOutputPercent, "%"))",
            "Temperature reading: \(text(controller.temperatureReading))",
            "Target RPMs: \(controller.targetRPMs.map { number($0, digits: 0) })",
            "Manual percent: \(number(controller.manualPercent, "%", digits: 0)), synced: \(controller.syncManualFans)",
            "Launch behavior: \(controller.launchBehavior.rawValue)",
            "Last error: \(controller.lastError ?? "none")"
        ])
    }

    /// 命令行导出没有控制器，只能列系统侧能查到的：注册状态、期望构建号和 launchd 里的服务摘要。
    @MainActor
    private static func standaloneControlSection() -> String {
        let registration = FanServiceManager.statusName(SMAppService.daemon(plistName: FanitoService.helperPlistName).status)
        return section("Fan control", [
            "Service registration (SMAppService): \(registration)",
            "Expected helper build: \(FanServiceManager.currentBuild)",
            "Helper label: \(FanitoService.helperBundleID)",
            "Running helper build / controller state: \(notInCommandLine)"
        ] + launchctlSummary())
    }

    private nonisolated static let launchctlTimeout: TimeInterval = 2

    private nonisolated static func launchctlSummary() -> [String] {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        process.arguments = ["print", "system/\(FanitoService.helperBundleID)"]
        let output = FileManager.default.temporaryDirectory.appendingPathComponent("fanito-launchctl-\(UUID().uuidString).txt")
        defer { try? FileManager.default.removeItem(at: output) }
        guard FileManager.default.createFile(atPath: output.path, contents: nil),
              let handle = try? FileHandle(forWritingTo: output) else { return ["launchctl: cannot create temporary file"] }
        process.standardOutput = handle
        process.standardError = handle
        do { try process.run() } catch { return ["launchctl: cannot run (\(error.localizedDescription))"] }
        let deadline = Date().addingTimeInterval(launchctlTimeout)
        while process.isRunning, Date() < deadline { Thread.sleep(forTimeInterval: 0.05) }
        if process.isRunning {
            process.terminate()
            process.waitUntilExit()
            return ["launchctl: timed out after \(Int(launchctlTimeout))s"]
        }
        try? handle.close()
        let text = (try? String(contentsOf: output, encoding: .utf8)) ?? ""
        return launchctlSummaryLines(output: text, status: process.terminationStatus)
    }

    /// 只留 state、pid、runs、last exit code 这几行；失败时写 launchctl 自己的说明。
    nonisolated static func launchctlSummaryLines(output: String, status: Int32) -> [String] {
        let lines = output.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
        guard status == 0 else {
            let reason = lines.first ?? "no output"
            return ["launchctl print: failed with status \(status) (\(reason))"]
        }
        let wanted = ["state = ", "pid = ", "runs = ", "last exit code = "]
        let kept = lines.filter { line in wanted.contains { line.hasPrefix($0) } }
        // 嵌套的服务块里也可能有同名行，只取第一次出现
        var seen = Set<String>()
        let summary = kept.filter { line in
            guard let key = wanted.first(where: { line.hasPrefix($0) }) else { return false }
            return seen.insert(key).inserted
        }
        return summary.isEmpty ? ["launchctl print: no state lines found"] : summary.map { "launchctl: \($0)" }
    }

    // MARK: - 偏好设置

    private nonisolated static func preferencesSection() -> String {
        let domain = Bundle.main.bundleIdentifier.flatMap { UserDefaults.standard.persistentDomain(forName: $0) } ?? [:]
        // NS 开头的是系统替 App 存的窗口位置、保存面板书签等，与排查无关，书签里还编码了路径
        let lines = domain.keys.filter { !$0.hasPrefix("NS") }.sorted().map { key -> String in
            // 曲线等 JSON 以 Data 存放，能当文本读就原样列出
            let raw = (domain[key] as? Data).flatMap { String(data: $0, encoding: .utf8) } ?? "\(domain[key] ?? "")"
            let value = raw.replacingOccurrences(of: "\n", with: " ")
            return "\(key) = \(value.count > 600 ? String(value.prefix(600)) + "…(truncated)" : value)"
        }
        return section("Preferences", lines.isEmpty ? ["(none)"] : lines)
    }

    // MARK: - 崩溃报告摘要

    private nonisolated static let crashWindow: TimeInterval = 7 * 86_400
    private nonisolated static let crashLimit = 5
    private nonisolated static let crashFileSizeLimit = 16 * 1_048_576
    private nonisolated static let crashFrameLimit = 15

    private nonisolated static func crashSection(now: Date = Date()) -> String {
        let directories = [
            FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/DiagnosticReports"),
            URL(fileURLWithPath: "/Library/Logs/DiagnosticReports")
        ]
        var lines: [String] = []
        var candidates: [(url: URL, modified: Date)] = []
        for directory in directories {
            do {
                let files = try FileManager.default.contentsOfDirectory(
                    at: directory, includingPropertiesForKeys: [.contentModificationDateKey]
                )
                for file in files where file.pathExtension == "ips" && isOurCrashFile(file.lastPathComponent) {
                    let modified = (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
                    if let modified, now.timeIntervalSince(modified) <= crashWindow { candidates.append((file, modified)) }
                }
            } catch {
                lines.append("Cannot read \(directory.path): \(error.localizedDescription)")
            }
        }
        candidates.sort { $0.modified > $1.modified }
        if candidates.isEmpty { lines.append("No Fanito crash reports in the last 7 days") }
        for candidate in candidates.prefix(crashLimit) {
            lines.append("")
            let size = (try? candidate.url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
            if size > crashFileSizeLimit {
                lines.append("\(candidate.url.path): skipped, file too large (\(size) bytes)")
            } else if let data = try? Data(contentsOf: candidate.url) {
                lines.append(contentsOf: crashSummary(path: candidate.url.path, data: data))
            } else {
                lines.append("\(candidate.url.path): cannot read file")
            }
        }
        return section("Crash reports (last 7 days)", lines)
    }

    nonisolated static func isOurCrashFile(_ name: String) -> Bool {
        name.hasPrefix("Fanito") || name.hasPrefix(FanitoService.helperBundleID)
    }

    /// 解析一份 .ips（第一行头部 JSON，其余是正文 JSON），只摘要关键字段。
    nonisolated static func crashSummary(path: String, data: Data) -> [String] {
        guard let newline = data.firstIndex(of: UInt8(ascii: "\n")),
              let header = try? JSONSerialization.jsonObject(with: data[..<newline]) as? [String: Any],
              let body = try? JSONSerialization.jsonObject(with: data[data.index(after: newline)...]) as? [String: Any]
        else { return ["\(path): not a readable .ips file"] }

        var lines = [path]
        lines.append("  Time: \(header["timestamp"] as? String ?? unavailable)")
        let process = header["app_name"] as? String ?? unavailable
        lines.append("  Process: \(process) \(header["app_version"] as? String ?? "")".trimmingCharacters(in: .whitespaces))
        let exception = body["exception"] as? [String: Any]
        lines.append("  Exception: \(exception?["type"] as? String ?? unavailable)")
        lines.append("  Signal: \(exception?["signal"] as? String ?? unavailable)")
        let termination = body["termination"] as? [String: Any]
        let reason = [termination?["namespace"] as? String, termination?["indicator"] as? String].compactMap { $0 }
        lines.append("  Termination: \(reason.isEmpty ? unavailable : reason.joined(separator: " "))")

        let threads = body["threads"] as? [[String: Any]] ?? []
        let index = body["faultingThread"] as? Int
        let crashed = index.flatMap { threads.indices.contains($0) ? threads[$0] : nil }
            ?? threads.first { $0["triggered"] as? Bool == true }
        guard let frames = crashed?["frames"] as? [[String: Any]] else {
            lines.append("  Crashed thread: not recorded")
            return lines
        }
        let images = body["usedImages"] as? [[String: Any]] ?? []
        lines.append("  Crashed thread \(index.map(String.init) ?? "?"), top \(min(frames.count, crashFrameLimit)) of \(frames.count) frames:")
        for (position, frame) in frames.prefix(crashFrameLimit).enumerated() {
            let imageIndex = frame["imageIndex"] as? Int
            let module = imageIndex.flatMap { images.indices.contains($0) ? images[$0]["name"] as? String : nil } ?? "?"
            let offset = frame["imageOffset"] as? Int ?? 0
            let location: String
            if let symbol = frame["symbol"] as? String {
                location = "\(symbol) + \(frame["symbolLocation"] as? Int ?? 0)"
            } else {
                location = "+0x" + String(offset, radix: 16)
            }
            lines.append("    \(position)  \(module)  \(location)")
        }
        return lines
    }

    // MARK: - 最近日志

    private nonisolated static let logTimeout: TimeInterval = 20
    private nonisolated static let logLineLimit = 3_000

    private nonisolated static func logSection() -> String {
        let predicate = "subsystem == \"\(FanitoService.appBundleID)\" OR subsystem == \"\(FanitoService.helperBundleID)\""
        let directory = FileManager.default.temporaryDirectory
        let output = directory.appendingPathComponent("fanito-log-\(UUID().uuidString).txt")
        let errors = directory.appendingPathComponent("fanito-log-\(UUID().uuidString).err")
        defer {
            try? FileManager.default.removeItem(at: output)
            try? FileManager.default.removeItem(at: errors)
        }
        guard FileManager.default.createFile(atPath: output.path, contents: nil),
              FileManager.default.createFile(atPath: errors.path, contents: nil),
              let outHandle = try? FileHandle(forWritingTo: output),
              let errHandle = try? FileHandle(forWritingTo: errors)
        else { return section("Recent log (last 24h)", ["Could not create temporary files for log output"]) }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/log")
        process.arguments = ["show", "--last", "24h", "--style", "compact", "--info", "--predicate", predicate]
        process.standardOutput = outHandle
        process.standardError = errHandle
        do {
            try process.run()
        } catch {
            return section("Recent log (last 24h)", ["Could not run /usr/bin/log: \(error.localizedDescription)"])
        }
        // 输出写文件而不是管道，免得缓冲区写满卡住子进程
        let deadline = Date().addingTimeInterval(logTimeout)
        while process.isRunning, Date() < deadline { Thread.sleep(forTimeInterval: 0.1) }
        var notes: [String] = []
        if process.isRunning {
            process.terminate()
            process.waitUntilExit()
            notes.append("log show timed out after \(Int(logTimeout))s and was stopped; output below may be incomplete")
        } else if process.terminationStatus != 0 {
            notes.append("log show exited with status \(process.terminationStatus)")
        }
        try? outHandle.close()
        try? errHandle.close()

        let stderr = (try? String(contentsOf: errors, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !stderr.isEmpty { notes.append("stderr: \(stderr)") }
        let body = (try? String(contentsOf: output, encoding: .utf8)) ?? ""
        var logLines = body.split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
        if logLines.count > logLineLimit {
            notes.append("truncated to the last \(logLineLimit) of \(logLines.count) lines")
            logLines = Array(logLines.suffix(logLineLimit))
        }
        if logLines.isEmpty { notes.append("no log lines returned") }
        return section("Recent log (last 24h)", notes.map { "[\($0)]" } + logLines)
    }
}
