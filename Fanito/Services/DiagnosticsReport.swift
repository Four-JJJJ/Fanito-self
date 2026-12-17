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
    nonisolated static let formatVersion = 3
    private nonisolated static let notInCommandLine = "not available in command-line export"

    /// 主线程取界面状态，随后在后台读传感器和日志，不卡住界面。
    @MainActor
    static func generate(monitor: SystemMonitor, fanController: FanController) async -> String {
        let snapshot = monitor.snapshot
        let notifications = await notificationStatus()
        let basics = basicsSection(snapshot: snapshot, notifications: notifications)
        let readings = readingsSection(snapshot: snapshot)
        let control = controlSection(fanController)
        let preferences = preferencesSection(presets: fanController.presets)
        return await Task.detached {
            assemble(basics: basics, readings: readings, control: control, preferences: preferences)
        }.value
    }

    @MainActor
    static func generateStandalone() -> String {
        assemble(basics: basicsSection(snapshot: nil, notifications: notInCommandLine),
                 readings: section("Current readings", [notInCommandLine]),
                 control: standaloneControlSection(), preferences: preferencesSection())
    }

    private nonisolated static func assemble(basics: String, readings: String, control: String, preferences: String) -> String {
        let sensors = sensorsSections()
        let entries = DiagnosticArchive.local.lines
        let decisions = DecisionLog.shared.lines
        let sections = [
            basics, installationSection(), hardwareSection(), readings, sensors.raw, sensors.evidence, control,
            preferences, crashSection(),
            section("Local diagnostics (MetricKit and main thread)", entries.isEmpty ? ["none"] : entries),
            section("Control decisions (this process)", decisions.isEmpty ? ["none"] : decisions)
        ]
        return sections.joined(separator: "\n\n") + "\n"
    }

    // 只允许指定格式的系统字段，不输出不受控的错误文案、偏好或路径。
    private nonisolated static func checked(_ value: String?, _ pattern: String) -> String {
        guard let value, value.range(of: #"\A(?:"# + pattern + #")\z"#, options: .regularExpression) != nil
        else { return unavailable }
        return value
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
        case .applications: "system applications folder"
        case .userApplications: "user applications folder"
        case .translocated: "translocated"
        case .mountedVolume: "mounted volume"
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
        return check == errSecSuccess ? "valid" : "INVALID (\(check))"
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
    static func readingsSection(snapshot: SystemSnapshot) -> String {
        let power = snapshot.power
        let drive = snapshot.driveHealth
        var lines: [String] = []
        let age = number(ProcessInfo.processInfo.systemUptime - snapshot.sampledAt, "s")
        lines.append("Snapshot age: \(age) (didSampleChip=\(snapshot.didSampleChip), didSampleSSD=\(snapshot.didSampleSSD))")
        lines.append("CPU temperature: \(number(power.cpuTemperatureCelsius, " C")) (source: \(DecisionEvent.sourceLabel(power.cpuTemperatureSource)))")
        lines.append("GPU temperature: \(number(power.gpuTemperatureCelsius, " C")) (source: \(DecisionEvent.sourceLabel(power.gpuTemperatureSource)))")
        lines.append("SSD temperature: \(number(drive.temperatureCelsius, " C")) stale=\(drive.temperatureIsStale) (source: \(DecisionEvent.sourceLabel(drive.temperatureSource)))")
        if let frame = snapshot.thermalFrame {
            let now = ProcessInfo.processInfo.systemUptime
            for (label, reading) in [("CPU", frame.cpu), ("GPU", frame.gpu), ("SSD", frame.ssd), ("Battery", frame.battery)] {
                guard let reading else { continue }
                let stamp = reading.stamp
                lines.append("  \(label): \(reading.quality.rawValue), count=\(reading.count), mean=\(number(reading.value)), max=\(number(reading.maximum)), age=\(number(now - stamp.capturedAt, "s")), source=\(DecisionEvent.sourceLabel(reading.source)), sample=\(stamp.epoch)/\(stamp.sampleID)")
            }
        }
        let percent = number(power.batteryPercent, "%", digits: 0)
        let batteryTemperature = number(power.batteryTemperatureCelsius, " C")
        lines.append("Battery: \(percent), temperature \(batteryTemperature), charging=\(power.isCharging), external power=\(power.isExternalPowerConnected)")
        lines.append("System load: \(number(power.systemLoadWatts, " W")) (source: \(DecisionEvent.sourceLabel(power.systemLoadSource)))")
        lines.append("Adapter input: \(number(power.adapterInputWatts, " W"))")
        lines.append("Reported fan count (FNum): \(power.reportedFanCount)")
        lines.append("Fans read: \(power.fans.count)")
        lines.append("Ftst set: \(text(power.fanForceTestSet))")
        for fan in power.fans {
            let speed = number(fan.revolutionsPerMinute, " rpm", digits: 0)
            let range = "min \(number(fan.minimumRPM, digits: 0)), max \(number(fan.maximumRPM, digits: 0))"
            lines.append("  Fan \(fan.index): \(speed), \(range), target \(number(fan.targetRPM, digits: 0)), manual \(text(fan.isManual))")
        }
        lines.append("Temperature sensors that fed the CPU/GPU averages this sample (\(power.temperatureSensors.count)):")
        for (index, sensor) in power.temperatureSensors.enumerated() {
            lines.append("  Sensor \(index + 1): \(number(sensor.valueCelsius, " C"))")
        }
        return section("Current readings", lines)
    }

    // MARK: - 原始传感器

    private nonisolated static func sensorsSections() -> (raw: String, evidence: String) {
        var lines = ["-- HID temperature services (usage page 0xff00, usage 5) --"]
        let hid = FanitoHIDTemperatureServiceReadings().map(SensorFixture.HID.init)
        if hid.isEmpty { lines.append("none found") }
        for entry in hid {
            lines.append("\(entry.name ?? "other"): \(number(entry.celsius, " C", digits: 2))")
        }

        lines.append("")
        lines.append("-- SMC temperature, fan and power keys --")
        let started = Date()
        let reader = SMCSensorReader()
        let enumeration = reader.enumerateKeys(
            readValue: SensorFixture.permitsRawValue,
            include: { $0.hasPrefix("T") || $0.hasPrefix("F") || $0 == "PSTR" || $0 == "#KEY" }
        )
        if let result = enumeration {
            let allowed = formatKeys(result.keys)
            lines.append("Total keys (#KEY): \(result.total), listed: \(allowed.count), "
                + "elapsed: \(String(format: "%.2f", Date().timeIntervalSince(started)))s")
            lines.append(enumerationStatusLine(result))
            lines.append(contentsOf: allowed)
        } else {
            lines.append("SMC unavailable: could not open AppleSMC or read #KEY")
        }
        let readings = hid.map { (name: $0.name ?? "", celsius: $0.celsius) }
        let keys = enumeration?.keys.filter { $0.value.map(SensorLimits.temperature.contains) == true }.map(\.name) ?? []
        return (section("Raw sensors", lines), temperatureEvidenceSection(hid: readings, keys: keys))
    }

    // MARK: - 温度来源证据

    private nonisolated static func probeReason(_ reason: String) -> String {
        checked(reason, #"IOReturn 0x[A-F0-9]{8}|SMC result 0x[A-F0-9]{2}|bad data size [0-9]+|invalid key name|cannot open AppleSMC|keyInfo ok but reading bytes failed"#)
    }

    nonisolated static func enumerationStatusLine(_ result: SMCSensorReader.Enumeration) -> String {
        if result.isComplete { return "Enumeration: complete" }
        var line = "Enumeration: INCOMPLETE (\(result.indexFailures) of \(result.total) index reads failed"
        if let index = result.interruptedAt { line += ", connection lost at index \(index)" }
        if !result.failureReasons.isEmpty { line += "; " + result.failureReasons.map(probeReason).joined(separator: ", ") }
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
                return "  \(key): read error (\(probeReason(reason)))"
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
            choice = "PMU tdie (estimated, \(tdieCount) services with valid readings)"
        } else {
            choice = "none"
        }
        return "\(title) would use: \(choice)"
    }

    /// 读得出有效温度（10–120 °C）的 HID 服务数：采样器会排除读不到或超范围的服务。
    nonisolated static func validHIDCount(_ hid: [(name: String, celsius: Double?)], matching: (String) -> Bool) -> Int {
        hid.filter { matching($0.name) && $0.celsius.map(SensorLimits.temperature.contains) == true }.count
    }

    private nonisolated static func temperatureEvidenceSection(hid: [(name: String, celsius: Double?)], keys: [String]) -> String {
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
                lines.append(sourceConclusion(title: "CPU", mtrCount: 0, table: nil, tdieCount: validTdie))
                let discovered = AppleChipSensors.unknownGPUKeys(keys)
                lines.append(discovered.isEmpty ? "GPU would use: none" :
                             "GPU would use: SMC Tg discovery (display only, \(discovered.count) keys)")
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
        keys.sorted { $0.name < $1.name }.compactMap { key in
            guard SensorFixture.permitsRawBytes(key),
                  checked(key.name, #"[#A-Za-z0-9! ]{4}"#) != unavailable else { return nil }
            let type = SensorTables.normalizedType(key.type).padding(toLength: 4, withPad: " ", startingAt: 0)
            let hex = key.bytes.isEmpty ? "unreadable" : key.bytes.map { String(format: "%02x", $0) }.joined(separator: " ")
            let value = key.value.map { String(format: "%.3f", $0) } ?? "undecoded"
            return "\(key.name)  \(type)  \(key.bytes.count)B  \(value)  [\(hex)]"
        }
    }

    // MARK: - 风扇控制状态

    @MainActor
    private static func controlSection(_ controller: FanController) -> String {
        func modeName(_ mode: FanController.Mode) -> String {
            switch mode {
            case .automatic: return "automatic"
            case .manual: return "manual"
            case .preset(let id):
                guard let index = controller.presets.firstIndex(where: { $0.id == id }),
                      let curve = controller.curve(for: id) else { return "missing preset" }
                return "preset #\(index + 1) sensor=\(curve.sensor.rawValue) aggregation=\(curve.aggregation.rawValue)"
            }
        }
        let registration = FanServiceManager.statusName(SMAppService.daemon(plistName: FanitoService.helperPlistName).status)
        let queried = controller.lastHelperBuildQueryAt.map { ", queried \(number(Date().timeIntervalSince($0), "s", digits: 0)) ago" } ?? ""
        let build = checked(controller.lastHelperBuildResult, #"running build [0-9.]{1,40}|no response \(timeout\)|failed \(NSCocoaErrorDomain -?[0-9]+\)"#)
        let state = switch controller.serviceState {
        case .checking: "checking"
        case .notInstalled: "notInstalled"
        case .requiresApproval: "requiresApproval"
        case .ready: "ready"
        case .unavailable: unavailable
        case .needsApplicationsFolder: "needsApplicationsFolder"
        }
        let confirmed = controller.confirmedTargets.sorted { $0.key < $1.key }.map { "\($0.key):\($0.value)" }
        return section("Fan control", [
            "Service registration (SMAppService): \(registration)",
            "Service state (controller): \(state)",
            "Expected helper build: \(FanServiceManager.currentBuild)",
            "Running helper build: \(build)\(queried)",
            "Helper label: \(FanitoService.helperBundleID)",
            "Requested mode: \(modeName(controller.mode))",
            "Control phase: \(controller.phase.rawValue)",
            "Active mode (hardware confirmed): \(controller.phase == .controlled ? modeName(controller.activeMode) : unavailable)",
            "Control temperature: \(number(controller.controlTemperature, " C"))",
            "Curve output: \(number(controller.curveOutputPercent, "%"))",
            "Planned RPMs: \(controller.targetRPMs.map { number($0, digits: 0) })",
            "Confirmed RPMs: \(controller.phase == .controlled ? confirmed.joined(separator: ",") : unavailable)",
            "Manual percent: \(number(controller.manualPercent, "%", digits: 0)), synced: \(controller.syncManualFans)",
            "Launch behavior: \(controller.launchBehavior.rawValue)",
            "Has error: \(controller.lastError != nil)"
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
        defer { try? handle.close() }
        process.standardOutput = handle
        process.standardError = handle
        do { try process.run() } catch { return ["launchctl: cannot run"] }
        let deadline = ProcessInfo.processInfo.systemUptime + launchctlTimeout
        while process.isRunning, ProcessInfo.processInfo.systemUptime < deadline { Thread.sleep(forTimeInterval: 0.05) }
        if process.isRunning {
            process.terminate()
            return ["launchctl: timed out after \(Int(launchctlTimeout))s"]
        }
        let text = (try? String(contentsOf: output, encoding: .utf8)) ?? ""
        return launchctlSummaryLines(output: text, status: process.terminationStatus)
    }

    nonisolated static func launchctlSummaryLines(output: String, status: Int32) -> [String] {
        guard status == 0 else { return ["launchctl print: failed with status \(status)"] }
        let lines = output.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
        let patterns = [
            #"state = (?:running|not running|waiting|exited|spawn scheduled|throttled)"#,
            #"runs = [0-9]+"#, #"pid = [0-9]+"#, #"last exit code = (?:-?[0-9]+|\(never exited\))"#
        ]
        let summary = patterns.compactMap { pattern in lines.first { checked($0, pattern) != unavailable } }
        return summary.isEmpty ? ["launchctl print: no state lines found"] : summary.map { "launchctl: \($0)" }
    }

    // MARK: - 偏好设置

    @MainActor
    private static func preferencesSection(presets: [FanPreset]? = nil) -> String {
        let domain = Bundle.main.bundleIdentifier.flatMap { UserDefaults.standard.persistentDomain(forName: $0) } ?? [:]
        return preferencesSection(domain: domain, presets: presets)
    }

    @MainActor
    static func preferencesSection(domain: [String: Any], presets: [FanPreset]? = nil) -> String {
        var lines: [String] = []
        let keys = [
            PreferenceKey.samplingInterval, PreferenceKey.cpuAlertThreshold, PreferenceKey.memoryAlertThreshold,
            PreferenceKey.diskAlertThreshold, PreferenceKey.temperatureAlertThreshold, PreferenceKey.notificationAlerts,
            PreferenceKey.alertSounds, PreferenceKey.repeatAlerts, FanPreferenceKey.manualPercent,
            FanPreferenceKey.syncManualFans, FanPreferenceKey.automaticRestoreDuration
        ]
        for key in keys {
            if let value = domain[key] as? NSNumber, value.doubleValue.isFinite {
                lines.append("\(key) = \(value.stringValue)")
            }
        }
        if let raw = domain[PreferenceKey.temperatureUnit] as? String, let unit = TemperatureUnit(rawValue: raw) {
            lines.append("temperatureUnit = \(unit.rawValue)")
        }
        // 图形界面沿用控制器过滤坏记录后的次序；命令行只读旧数据，不触发迁移。
        if let presets {
            for (index, preset) in presets.enumerated() {
                lines.append("preset #\(index + 1) sensor=\(preset.curve.sensor.rawValue) aggregation=\(preset.curve.aggregation.rawValue)")
            }
        } else if let data = domain[FanPreferenceKey.customPresets] as? Data,
           let payload = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let presets = payload["presets"] as? [Any] {
            for (index, item) in presets.enumerated() {
                guard let preset = item as? [String: Any], let curve = preset["curve"] as? [String: Any],
                      let raw = curve["sensor"] as? String, let sensor = FanCurveSensor(rawValue: raw) else { continue }
                let ordinal = BuiltInCoolingPreset.allCases.count + index + 1
                lines.append("preset #\(ordinal) sensor=\(sensor.rawValue)")
            }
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
                lines.append("Cannot read \(crashLocation(directory.path))")
            }
        }
        candidates.sort { $0.modified > $1.modified }
        if candidates.isEmpty { lines.append("No Fanito crash reports in the last 7 days") }
        for candidate in candidates.prefix(crashLimit) {
            lines.append("")
            let size = (try? candidate.url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
            if size > crashFileSizeLimit {
                lines.append("\(crashLocation(candidate.url.path)): skipped, file too large (\(size) bytes)")
            } else if let data = try? Data(contentsOf: candidate.url) {
                lines.append(contentsOf: crashSummary(path: candidate.url.path, data: data))
            } else {
                lines.append("\(crashLocation(candidate.url.path)): cannot read file")
            }
        }
        return section("Crash reports (last 7 days)", lines)
    }

    nonisolated static func isOurCrashFile(_ name: String) -> Bool {
        name.hasPrefix("Fanito-") || name.hasPrefix(FanitoService.helperBundleID + "-")
    }

    private nonisolated static func crashLocation(_ path: String) -> String {
        if path.hasPrefix(NSHomeDirectory() + "/Library/Logs/") { return "Crash report (user logs)" }
        if path.hasPrefix("/Library/Logs/") { return "Crash report (system logs)" }
        return "Crash report (other location)"
    }

    /// 解析一份 .ips（第一行头部 JSON，其余是正文 JSON），只摘要关键字段。
    nonisolated static func crashSummary(path: String, data: Data) -> [String] {
        guard let newline = data.firstIndex(of: UInt8(ascii: "\n")),
              let header = try? JSONSerialization.jsonObject(with: data[..<newline]) as? [String: Any],
              let body = try? JSONSerialization.jsonObject(with: data[data.index(after: newline)...]) as? [String: Any]
        else { return ["\(crashLocation(path)): not a readable .ips file"] }

        var lines = [crashLocation(path)]
        lines.append("  Time: \(checked(header["timestamp"] as? String, #"[0-9+.: -]{10,40}"#))")
        let process = header["app_name"] as? String
        let name = process == "Fanito" || process == FanitoService.helperBundleID ? process : nil
        lines.append("  Process: \(name ?? unavailable) \(checked(header["app_version"] as? String, #"[0-9.]{1,40}"#))")
        let exception = body["exception"] as? [String: Any]
        lines.append("  Exception: \(checked(exception?["type"] as? String, #"EXC_[A-Z_]{2,32}"#))")
        lines.append("  Signal: \(checked(exception?["signal"] as? String, #"SIG[A-Z]{2,12}"#))")
        let termination = body["termination"] as? [String: Any]
        lines.append("  Termination: \(checked(termination?["namespace"] as? String, #"SIGNAL|DYLD|CODESIGNING|WATCHDOG|RESOURCE|TCC"#))")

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
            let name = imageIndex.flatMap { images.indices.contains($0) ? images[$0]["name"] as? String : nil }
            let module = name == "Fanito" || name == FanitoService.helperBundleID ? name ?? "?" : "external"
            let offset = frame["imageOffset"] as? Int ?? 0
            lines.append("    \(position)  \(module)  +0x\(String(offset, radix: 16))")
        }
        return lines
    }
}
