import XCTest
@testable import Fanito

final class DiagnosticsReportTests: XCTestCase {
    @MainActor
    func testReportSharesOnlyTypedPreferencesAndPresetNumbers() throws {
        let preset = CustomCoolingPreset(name: "PrivateClient", curve: BuiltInCoolingPreset.balanced.factoryCurve)
        let payload = try JSONEncoder().encode([preset])
        let report = DiagnosticsReport.preferencesSection(domain: [
            FanPreferenceKey.customPresets: Data(#"{"version":2,"presets":\#(String(decoding: payload, as: UTF8.self))}"#.utf8),
            FanPreferenceKey.lastMode: "preset:custom:\(preset.id)",
            PreferenceKey.samplingInterval: 5, PreferenceKey.temperatureUnit: "fahrenheit",
            PreferenceKey.fontFamily: "/Users/PrivateClient/path",
            PreferenceKey.alertSounds: "PrivateClient", "future": "PrivateClient"
        ])
        XCTAssertFalse(report.contains("PrivateClient"))
        XCTAssertFalse(report.contains(preset.id.uuidString))
        XCTAssertTrue(report.contains("preset #4"))
        XCTAssertTrue(report.contains("samplingInterval = 5"))
        XCTAssertTrue(report.contains("temperatureUnit = fahrenheit"))
    }

    @MainActor
    func testGUIUsesTheSamePresetOrderForPreferencesAndControl() {
        let preset = FanPreset(id: .custom(UUID()), title: "PrivateClient", curve: BuiltInCoolingPreset.quiet.factoryCurve,
                               isRunning: true)
        let report = DiagnosticsReport.preferencesSection(domain: [:], presets: [preset])
        XCTAssertTrue(report.contains("preset #1 sensor=maxChip"))
        XCTAssertFalse(report.contains("PrivateClient"))
        XCTAssertFalse(report.contains(preset.id.token))
    }

    func testDecisionRingAggregatesOnlyNormalFramesAndPreservesRollbackEvidence() {
        let log = DecisionLog(capacity: 4, window: 10)
        let sample = SampleStamp(epoch: 0, sampleID: 1, capturedAt: 1)
        let normal = DecisionEvent(phase: .controlled, sample: sample, source: "cpu",
                                   rawPercent: 75, limitedPercent: 65, actualRPMs: [0: 1740, 1: 1750])
        log.record(normal, at: 2)
        log.record(normal, at: 3)
        log.record(normal, at: 13)
        XCTAssertEqual(log.lines.count, 2)
        XCTAssertTrue(log.lines[0].contains("count=2"))
        XCTAssertTrue(log.lines[0].contains("age=2.00"))
        for fragment in ["source=cpu", "raw=75", "limited=65", "0:1740", "1:1750"] {
            XCTAssertTrue(log.lines[0].contains(fragment))
        }
        let id = UUID(), token = UUID()
        let failed = ControlReceipt(requestID: id, lease: token, phase: .recoveryRequired,
                                    targets: [0: 2000, 1: 2200], modes: [0: 0, 1: 1],
                                    failure: HelperControlFailure(code: .smcOperationFailed, smcKey: "F1Tg",
                                                                  resultCode: 42, message: "PrivateClient"),
                                    rollbackFailed: true, fault: "PrivateClient", durationMS: 80)
        log.record(failed, at: 14)
        log.record(failed, at: 15)
        log.record(DecisionEvent(phase: .released, source: "PrivateClient"), at: 16)
        let lines = log.lines
        XCTAssertEqual(lines.count, 4)
        XCTAssertTrue(lines[0].contains("controlled"))
        for line in lines[1...2] {
            for fragment in [id.uuidString, "1:2200", "1:1", "F1Tg", "42", "rollbackFailed=true", "80ms"] {
                XCTAssertTrue(line.contains(fragment), line)
            }
        }
        XCTAssertTrue(lines[3].contains("released"))
        XCTAssertFalse(lines.joined().contains("PrivateClient"))
        XCTAssertFalse(lines.joined().contains(token.uuidString))
    }

    func testGuardEvidenceOnlyIncludesKnownFaultLabels() {
        let log = DecisionLog()
        log.record(DecisionEvent(phase: .controlled, actualRPMs: [0: 0], targets: [0: 2000], modes: [0: 1]))
        log.record(DecisionEvent(phase: .releasing, fault: "fan0.stalled"))
        XCTAssertTrue(log.lines[0].contains("actual=0:0"))
        XCTAssertTrue(log.lines[0].contains("targets=0:2000"))
        XCTAssertTrue(log.lines[0].contains("modes=0:1"))
        XCTAssertTrue(log.lines[1].contains("fault=fan0.stalled"))
    }

    func testAlternatingGuardAndRenewalFramesCoalesceAcrossAWindow() {
        let log = DecisionLog()
        for index in 1...3 {
            log.record(DecisionEvent(phase: .controlled, actualRPMs: [0: Double(index)], modes: [0: 1]))
            log.record(ControlReceipt(requestID: UUID(), phase: .controlled))
        }
        XCTAssertEqual(log.lines.count, 2)
        XCTAssertTrue(log.lines.allSatisfy { $0.contains("count=3") })
    }

    func testStallProbeKeepsOneOutstandingPingAndRecordsEachStallOnce() {
        var probe = MainThreadProbe()
        XCTAssertTrue(probe.tick(at: 1).sendPing)
        XCTAssertFalse(probe.tick(at: 2).sendPing)
        XCTAssertNil(probe.tick(at: 3).stall)
        XCTAssertEqual(probe.tick(at: 4).stall, 3)
        XCTAssertNil(probe.tick(at: 5).stall)
        probe.acknowledge()
        XCTAssertTrue(probe.tick(at: 6).sendPing)
        XCTAssertEqual(probe.tick(at: 9).stall, 3)
    }

    func testStallEndingBetweenTicksStillRecordsTheElapsedDelay() {
        var probe = MainThreadProbe()
        XCTAssertTrue(probe.tick(at: 1).sendPing)
        XCTAssertNil(probe.tick(at: 3).stall)
        XCTAssertEqual(probe.acknowledge(at: 3.25), 2.25)
        XCTAssertTrue(probe.tick(at: 4).sendPing)
        XCTAssertEqual(probe.tick(at: 7).stall, 3)
        XCTAssertNil(probe.acknowledge(at: 7.1))
    }

    func testLocalMetricArchiveRejectsFreeTextAndSurvivesRelaunch() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("diagnostics.json")
        let archive = DiagnosticArchive(url: url, limit: 3)
        archive.append([.stall(5), .crash(signal: 11, exception: 1), .hang(2.5), .cpu(seconds: 15, sampled: 30)])
        let loaded = DiagnosticArchive(url: url, limit: 3)
        XCTAssertEqual(loaded.entries, [.crash(signal: 11, exception: 1), .hang(2.5), .cpu(seconds: 15, sampled: 30)])
        try Data(#"[{"hang":{"_0":"PrivateClient"}}]"#.utf8).write(to: url)
        XCTAssertTrue(DiagnosticArchive(url: url).entries.isEmpty)
    }

    @MainActor
    func testSnapshotExportDoesNotIncludeFreeTextFromSensorsOrHost() {
        var snapshot = SystemSnapshot()
        snapshot.host.chip = "PrivateClient"
        snapshot.host.model = "/Volumes/PrivateClient"
        snapshot.power.cpuTemperatureSource = "PrivateClient"
        snapshot.power.gpuTemperatureSource = "HID MTR"
        snapshot.power.fans = [FanUsage(index: 1, name: "PrivateClient", revolutionsPerMinute: 2048)]
        snapshot.power.temperatureSensors = [TemperatureSensor(name: "PrivateClient", valueCelsius: 62)]
        let report = DiagnosticsReport.readingsSection(snapshot: snapshot)
        XCTAssertFalse(report.contains("PrivateClient"))
        XCTAssertTrue(report.contains("2048 rpm"))
        XCTAssertTrue(report.contains("HID MTR"))
    }

    func testReportDoesNotTrustFreeTextFromCrashOrService() {
        let path = "/Users/alice/private/Secret.ips"
        let raw = String(decoding: fakeCrash(frameCount: 2), as: UTF8.self)
            .replacingOccurrences(of: "Segmentation fault: 11", with: path)
            .replacingOccurrences(of: "fn0", with: "MySecret")
            .replacingOccurrences(of: "libsystem_kernel.dylib", with: "Secret")
        let lines = DiagnosticsReport.crashSummary(path: path, data: Data(raw.utf8))
        XCTAssertFalse(lines.joined().contains("Secret"))
        XCTAssertTrue(lines.contains("  Signal: SIGSEGV"))
        for code: Int32 in [0, 113] {
            let summary = DiagnosticsReport.launchctlSummaryLines(output: "state = " + path, status: code)
            XCTAssertFalse(summary.joined().contains("Secret"))
        }
    }

    func testReportAllowsOnlyBoundedSensorData() {
        let lines = DiagnosticsReport.formatKeys([
            .init(name: "OSK0", type: "ch8*", bytes: [1], value: nil),
            .init(name: "Txyz", type: "ch8*", bytes: Array(repeating: 0x41, count: 32), value: nil),
            .init(name: "F0Tg", type: "fpe2", bytes: [0x10, 0], value: 1024)
        ])
        XCTAssertEqual(lines, ["F0Tg  fpe2  2B  1024.000  [10 00]"])
    }

    func testSensorReportPreservesZeroPaddedNumericFormats() {
        let lines = DiagnosticsReport.formatKeys([
            .init(name: "Tp00", type: "0x666C7400", bytes: [0, 0, 12, 66], value: 35)
        ])
        XCTAssertEqual(lines, ["Tp00  flt   4B  35.000  [00 00 0c 42]"])
    }

    func testDiagnosticProbesCannotExportUnexpectedStringsOrWrongWidth() {
        let reason = "/Users/PrivateClient/project"
        let lines = DiagnosticsReport.candidateKeyLines(["Tp05"], probes: ["Tp05": .readError(reason)])
        XCTAssertEqual(lines, ["  Tp05: read error (unavailable)"])
        let enumeration = SMCSensorReader.Enumeration(total: 1, keys: [], indexFailures: 1, failureReasons: [reason])
        XCTAssertFalse(DiagnosticsReport.enumerationStatusLine(enumeration).contains(reason))
        XCTAssertTrue(DiagnosticsReport.formatKeys([
            .init(name: "Tp05", type: "flt ", bytes: [1, 2, 3, 4, 5, 6, 7, 8], value: nil)
        ]).isEmpty)
    }

    func testSourceConclusionFollowsSamplerOrder() {
        let table = (source: "SMC M5 table", valid: 14, total: 18)
        XCTAssertEqual(
            DiagnosticsReport.sourceConclusion(title: "CPU", mtrCount: 0, table: table, tdieCount: 4),
            "CPU would use: SMC M5 table (14 of 18 keys valid)"
        )
        XCTAssertEqual(
            DiagnosticsReport.sourceConclusion(title: "CPU", mtrCount: 6, table: table, tdieCount: 4),
            "CPU would use: HID MTR (6 services with valid readings)"
        )
        XCTAssertEqual(
            DiagnosticsReport.sourceConclusion(
                title: "CPU", mtrCount: 0, table: (source: "SMC M5 table", valid: 0, total: 18), tdieCount: 4
            ),
            "CPU would use: PMU tdie (estimated, 4 services with valid readings)"
        )
        XCTAssertEqual(
            DiagnosticsReport.sourceConclusion(title: "GPU", mtrCount: 0, table: nil, tdieCount: nil),
            "GPU would use: none"
        )
    }

    /// 结论只数读得出有效温度的 HID 服务：服务在但读不到（或超范围）时，采样器会转用 SMC 键表。
    func testValidHIDCountIgnoresServicesWithoutValidReadings() {
        let hid: [(name: String, celsius: Double?)] = [
            ("GPU MTR Temp Sensor1", nil), ("GPU MTR Temp Sensor2", 0), ("GPU MTR Temp Sensor3", 45),
            ("PMU tdie1", 50), ("NAND CH0 temp", 40)
        ]
        XCTAssertEqual(DiagnosticsReport.validHIDCount(hid) { $0.hasPrefix("GPU MTR Temp") }, 1)
        XCTAssertEqual(DiagnosticsReport.validHIDCount(hid) { $0.hasPrefix("pACC MTR Temp") }, 0)
    }

    func testValidKeyCountOnlyCountsInRangeValues() {
        let probes: [String: SMCSensorReader.KeyProbe] = [
            "Tp00": .value(.init(name: "Tp00", type: "flt ", bytes: [], value: 45)),
            "Tp04": .value(.init(name: "Tp04", type: "flt ", bytes: [], value: 0)),
            "Tp08": .missing
        ]
        XCTAssertEqual(DiagnosticsReport.validKeyCount(["Tp00", "Tp04", "Tp08", "Tp0C"], probes: probes), 1)
    }

    func testLaunchctlSummaryKeepsOnlyKeyLinesFirstOccurrence() {
        let output = """
        system/com.seaony.Fanito.helper = {
        \tactive count = 1
        \tstate = running
        \tprogram = /x/helper
        \truns = 3
        \tpid = 412
        \tlast exit code = (never exited)
        \tspawn type = daemon
        \tproperties = {
        \t\tstate = nested
        \t}
        }
        """
        XCTAssertEqual(
            DiagnosticsReport.launchctlSummaryLines(output: output, status: 0),
            ["launchctl: state = running", "launchctl: runs = 3", "launchctl: pid = 412",
             "launchctl: last exit code = (never exited)"]
        )
        let failed = DiagnosticsReport.launchctlSummaryLines(output: "Could not find service\n", status: 113)
        XCTAssertEqual(failed, ["launchctl print: failed with status 113"])
    }

    func testBundleLocationClassification() {
        let home = "/Users/alice"
        let classify = { DiagnosticsReport.classifyBundleLocation($0, home: home) }
        XCTAssertEqual(classify("/Applications/Fanito.app"), .applications)
        XCTAssertEqual(classify("/Users/alice/Applications/Fanito.app"), .userApplications)
        XCTAssertEqual(classify("/private/var/folders/ab/T/AppTranslocation/X/d/Fanito.app"), .translocated)
        XCTAssertEqual(classify("/Volumes/Fanito/Fanito.app"), .mountedVolume)
        XCTAssertEqual(classify("/Users/alice/Downloads/Fanito.app"), .other)
    }

    func testCrashFileNameFilter() {
        XCTAssertTrue(DiagnosticsReport.isOurCrashFile("Fanito-2026-12-16-010101.ips"))
        XCTAssertTrue(DiagnosticsReport.isOurCrashFile("\(FanitoService.helperBundleID)-2026-12-16.ips"))
        XCTAssertFalse(DiagnosticsReport.isOurCrashFile("Other-2026-12-16.ips"))
    }

    private func fakeCrash(frameCount: Int) -> Data {
        let header = #"{"app_name":"Fanito","app_version":"1.2.0","timestamp":"2026-12-16 03:21:45.00 -0800"}"#
        let frames = (0..<frameCount).map { index in
            index == 1
                ? #"{"imageIndex":1,"imageOffset":4096}"#
                : #"{"imageIndex":0,"imageOffset":100,"symbol":"fn\#(index)","symbolLocation":8}"#
        }.joined(separator: ",")
        let body = """
        {"exception":{"type":"EXC_BAD_ACCESS","signal":"SIGSEGV"},
         "termination":{"namespace":"SIGNAL","indicator":"Segmentation fault: 11"},
         "faultingThread":1,
         "threads":[{"frames":[]},{"triggered":true,"frames":[\(frames)]}],
         "usedImages":[{"name":"Fanito","path":"/Users/alice/x"},{"name":"libsystem_kernel.dylib"}]}
        """
        return Data((header + "\n" + body).utf8)
    }

    func testCrashSummaryKeepsKeyFieldsAndLimitsFrames() {
        let lines = DiagnosticsReport.crashSummary(path: "/tmp/Fanito.ips", data: fakeCrash(frameCount: 30))
        XCTAssertEqual(lines[0], "Crash report (other location)")
        XCTAssertTrue(lines.contains("  Time: 2026-12-16 03:21:45.00 -0800"))
        XCTAssertTrue(lines.contains("  Exception: EXC_BAD_ACCESS"))
        XCTAssertTrue(lines.contains("  Signal: SIGSEGV"))
        XCTAssertTrue(lines.contains("  Termination: SIGNAL"))
        XCTAssertTrue(lines.contains("  Crashed thread 1, top 15 of 30 frames:"))
        XCTAssertTrue(lines.contains("    0  Fanito  +0x64"))
        XCTAssertTrue(lines.contains("    1  external  +0x1000"))
        XCTAssertEqual(lines.filter { $0.hasPrefix("    ") }.count, 15)
        XCTAssertFalse(lines.joined().contains("/Users/alice"), "不带镜像路径")
    }

    func testCrashSummaryHandlesUnreadableFile() {
        let lines = DiagnosticsReport.crashSummary(path: "/tmp/a.ips", data: Data("not json".utf8))
        XCTAssertEqual(lines, ["Crash report (other location): not a readable .ips file"])
    }

    func testCandidateKeyLinesDistinguishMissingReadErrorOutOfRangeAndValid() {
        let probes: [String: SMCSensorReader.KeyProbe] = [
            "Tp00": .value(.init(name: "Tp00", type: "flt ", bytes: [0, 0, 0, 0], value: 45.5)),
            "Tp04": .value(.init(name: "Tp04", type: "flt ", bytes: [0, 0, 0, 0], value: 0)),
            "Tp08": .value(.init(name: "Tp08", type: "????", bytes: [1, 2], value: nil)),
            "Tp0C": .missing,
            "Tp0D": .readError("IOReturn 0xE0000001")
        ]
        let lines = DiagnosticsReport.candidateKeyLines(["Tp00", "Tp04", "Tp08", "Tp0C", "Tp0D", "Tp0E"], probes: probes)
        XCTAssertEqual(lines[0], "  Tp00: 45.50 C")
        XCTAssertEqual(lines[1], "  Tp04: out of range (0.00 C)")
        XCTAssertTrue(lines[2].contains("undecoded"))
        XCTAssertTrue(lines[3].contains("missing"))
        XCTAssertEqual(lines[4], "  Tp0D: read error (IOReturn 0xE0000001)")
        XCTAssertFalse(lines[4].contains("missing"), "通信故障不能报成键不存在")
        XCTAssertTrue(lines[5].contains("not probed"))
    }

    func testEnumerationStatusLineShowsCompletenessAndReasons() {
        let complete = SMCSensorReader.Enumeration(total: 5, keys: [])
        XCTAssertEqual(DiagnosticsReport.enumerationStatusLine(complete), "Enumeration: complete")
        let broken = SMCSensorReader.Enumeration(
            total: 100, keys: [], indexFailures: 3, failureReasons: ["IOReturn 0xE00002D6"], interruptedAt: 40
        )
        let line = DiagnosticsReport.enumerationStatusLine(broken)
        XCTAssertTrue(line.contains("INCOMPLETE"))
        XCTAssertTrue(line.contains("3 of 100"))
        XCTAssertTrue(line.contains("lost at index 40"))
        XCTAssertTrue(line.contains("IOReturn 0xE00002D6"))
    }

    func testStandaloneExitDescriptionUsesStoredMarker() {
        let describe = AppLifecycleLog.standaloneExitDescription
        XCTAssertEqual(describe(true, false), "unexpected (crash, force quit or power loss)")
        XCTAssertTrue(describe(true, true).hasPrefix("app is running now"))
        XCTAssertEqual(describe(false, false), "normal")
        XCTAssertEqual(describe(false, true), "normal")
        XCTAssertEqual(describe(nil, false), "no record (first launch)")
    }

    func testStoredRunningMarkerIsReadOnly() throws {
        let name = "fanito.tests.marker.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }

        XCTAssertNil(AppLifecycleLog.storedRunningMarker(defaults: defaults))
        defaults.set(true, forKey: AppLifecycleLog.runningKey)
        XCTAssertEqual(AppLifecycleLog.storedRunningMarker(defaults: defaults), true)
        XCTAssertEqual(AppLifecycleLog.storedRunningMarker(defaults: defaults), true, "查询不清标记")
        defaults.set(false, forKey: AppLifecycleLog.runningKey)
        XCTAssertEqual(AppLifecycleLog.storedRunningMarker(defaults: defaults), false)
    }

    func testPreviousUnexpectedExitIsDetectedFromRunningMarker() throws {
        let name = "fanito.tests.lifecycle.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }

        AppLifecycleLog.recordLaunch(defaults: defaults, info: [:])
        XCTAssertNil(AppLifecycleLog.previousExitWasUnexpected, "首次运行没有记录")
        AppLifecycleLog.recordLaunch(defaults: defaults, info: [:])
        XCTAssertEqual(AppLifecycleLog.previousExitWasUnexpected, true, "没走正常退出就再次启动")
        AppLifecycleLog.recordNormalExit(defaults: defaults)
        AppLifecycleLog.recordLaunch(defaults: defaults, info: [:])
        XCTAssertEqual(AppLifecycleLog.previousExitWasUnexpected, false)
    }

    @MainActor
    func testHelperBuildQueryDescriptions() {
        XCTAssertEqual(FanController.describeBuildQuery(build: "15", failure: nil), "running build 15")
        let timeout = HelperClientError(message: "x", isConnectionFailure: true, isTimeout: true)
        XCTAssertEqual(FanController.describeBuildQuery(build: nil, failure: timeout), "no response (timeout)")
        let underlying = NSError(domain: NSCocoaErrorDomain, code: 4097)
        let refused = HelperClientError(message: "x", isConnectionFailure: true, underlying: underlying)
        XCTAssertEqual(FanController.describeBuildQuery(build: nil, failure: refused), "failed (NSCocoaErrorDomain 4097)")
    }
}
