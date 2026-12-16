import XCTest
@testable import Fanito

final class DiagnosticsReportTests: XCTestCase {
    func testRedactReplacesHomeAndPathComponentButKeepsBundleIdentifiers() {
        let text = "path /Users/alice/Library/Logs/x, other /var/alice/x, user alice, id \(FanitoService.appBundleID)"
        let result = DiagnosticsReport.redact(text, homes: ["/Users/alice"], user: "alice")
        XCTAssertEqual(result, "path ~/Library/Logs/x, other /var/<user>/x, user alice, id \(FanitoService.appBundleID)")
    }

    func testRedactKeepsIdentifierEvenWhenItContainsTheUserName() {
        let result = DiagnosticsReport.redact("log com.seaony.Fanito at /tmp/seaony/x", homes: [], user: "seaony")
        XCTAssertEqual(result, "log com.seaony.Fanito at /tmp/<user>/x")
    }

    func testRedactIsCaseInsensitiveForPaths() {
        let result = DiagnosticsReport.redact("/Users/Alice/Library and /tmp/ALICE/x", homes: ["/Users/alice"], user: "alice")
        XCTAssertEqual(result, "~/Library and /tmp/<user>/x")
    }

    func testRedactLeavesProseAloneForShortUserNames() {
        let prose = "Left fan, fan.lastMode = 1, min 1200, max 5800, test run, Fanito.fan-1"
        for user in ["fan", "test", "max"] {
            XCTAssertEqual(DiagnosticsReport.redact(prose, homes: ["/Users/\(user)"], user: user), prose, user)
        }
        XCTAssertEqual(
            DiagnosticsReport.redact("/Users/fan/Library/x fan", homes: ["/Users/fan"], user: "fan"), "~/Library/x fan"
        )
    }

    func testRedactDoesNotTouchPathsWithLongerNames() {
        XCTAssertEqual(
            DiagnosticsReport.redact("/Users/bobcat/x /tmp/bobcat/y", homes: ["/Users/bob"], user: "bob"),
            "/Users/bobcat/x /tmp/bobcat/y"
        )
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
            "CPU would use: PMU tdie (4 services with valid readings)"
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
        XCTAssertEqual(failed, ["launchctl print: failed with status 113 (Could not find service)"])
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
        XCTAssertFalse(DiagnosticsReport.isOurCrashFile("Safari-2026-12-16.ips"))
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
        XCTAssertEqual(lines[0], "/tmp/Fanito.ips")
        XCTAssertTrue(lines.contains("  Time: 2026-12-16 03:21:45.00 -0800"))
        XCTAssertTrue(lines.contains("  Exception: EXC_BAD_ACCESS"))
        XCTAssertTrue(lines.contains("  Signal: SIGSEGV"))
        XCTAssertTrue(lines.contains("  Termination: SIGNAL Segmentation fault: 11"))
        XCTAssertTrue(lines.contains("  Crashed thread 1, top 15 of 30 frames:"))
        XCTAssertTrue(lines.contains("    0  Fanito  fn0 + 8"))
        XCTAssertTrue(lines.contains("    1  libsystem_kernel.dylib  +0x1000"))
        XCTAssertEqual(lines.filter { $0.hasPrefix("    ") }.count, 15)
        XCTAssertFalse(lines.joined().contains("/Users/alice"), "不带镜像路径")
    }

    func testCrashSummaryHandlesUnreadableFile() {
        let lines = DiagnosticsReport.crashSummary(path: "/tmp/a.ips", data: Data("not json".utf8))
        XCTAssertEqual(lines, ["/tmp/a.ips: not a readable .ips file"])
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
