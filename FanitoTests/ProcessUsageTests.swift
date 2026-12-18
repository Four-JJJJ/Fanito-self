import AppKit
import XCTest
@testable import Fanito

@MainActor
final class ProcessUsageTests: XCTestCase {
    private let chrome = "/Applications/Google Chrome.app"
    private let xcode = "/Applications/Xcode.app"

    func testParseKeepsPathsWithSpacesAndSkipsPsItself() throws {
        let renderer = "\(chrome)/Contents/Frameworks/Google Chrome Framework.framework/Versions/1/Helpers/"
            + "Google Chrome Helper (Renderer).app/Contents/MacOS/Google Chrome Helper (Renderer)"
        let output = """
                1   0.9 /sbin/launchd
              171  19.9 /System/Library/PrivateFrameworks/SkyLight.framework/Resources/WindowServer
              500  12.5 \(renderer)
              999   3.0 /bin/ps
            not a process line
            """
        let samples = ProcessCPU.parse(output, excluding: 999)
        XCTAssertEqual(samples.map(\.pid), [1, 171, 500])
        XCTAssertEqual(samples[1].percent, 19.9)
        XCTAssertEqual(samples[2].path, renderer)
    }

    func testGroupsHelpersUnderOutermostAppAndUsesWholeMachineShare() throws {
        let samples = [
            sample(1, 20, "\(chrome)/Contents/MacOS/Google Chrome"),
            sample(2, 40, "\(chrome)/Contents/Frameworks/Google Chrome Framework.framework/Helpers/Google Chrome Helper (Renderer).app/Contents/MacOS/Google Chrome Helper (Renderer)"),
            sample(3, 20, "\(chrome)/Contents/Frameworks/Google Chrome Framework.framework/Helpers/Google Chrome Helper (GPU).app/Contents/MacOS/Google Chrome Helper (GPU)"),
            sample(4, 100, "\(xcode)/Contents/Developer/Toolchains/XcodeDefault.xctoolchain/usr/bin/swift-frontend"),
            sample(5, 100, "\(xcode)/Contents/Developer/Toolchains/XcodeDefault.xctoolchain/usr/bin/swift-frontend"),
            sample(6, 30, "\(xcode)/Contents/MacOS/Xcode"),
            sample(7, 0, "/sbin/launchd"),
        ]
        let snapshot = ProcessCPU.group(samples, cores: 8)
        XCTAssertEqual(snapshot.processCount, 7)
        XCTAssertEqual(snapshot.groups.map(\.id), [xcode, chrome, "/sbin/launchd"])

        let first = snapshot.groups[0]
        XCTAssertEqual(first.name, "Xcode")
        XCTAssertEqual(first.kind, .app)
        XCTAssertEqual(first.bundlePath, xcode)
        XCTAssertEqual(first.processCount, 3)
        XCTAssertEqual(first.perCorePercent, 230, accuracy: 0.001)
        XCTAssertEqual(first.percent, 28.75, accuracy: 0.001)

        let second = snapshot.groups[1]
        XCTAssertEqual(second.name, "Google Chrome")
        XCTAssertEqual(second.processCount, 3)
        XCTAssertEqual(second.percent, 10, accuracy: 0.001)
    }

    func testKnownSystemProcessesGetFriendlyGroups() throws {
        let samples = [
            sample(1, 30, "/System/Library/Frameworks/CoreServices.framework/Versions/A/Frameworks/Metadata.framework/Versions/A/Support/mds_stores"),
            sample(2, 10, "/System/Library/Frameworks/CoreServices.framework/Versions/A/Frameworks/Metadata.framework/Versions/A/Support/mdworker_shared"),
            sample(6, 20, "/System/Library/Frameworks/CoreServices.framework/Versions/A/Frameworks/Metadata.framework/Versions/A/Support/corespotlightd"),
            sample(3, 25, "/System/Library/PrivateFrameworks/SkyLight.framework/Resources/WindowServer"),
            sample(4, 12, "/System/Library/Frameworks/WebKit.framework/Versions/A/XPCServices/com.apple.WebKit.WebContent.xpc/Contents/MacOS/com.apple.WebKit.WebContent"),
            sample(5, 8, "/System/Library/Frameworks/WebKit.framework/Versions/A/XPCServices/com.apple.WebKit.GPU.xpc/Contents/MacOS/com.apple.WebKit.GPU"),
        ]
        let groups = Dictionary(uniqueKeysWithValues: ProcessCPU.group(samples, cores: 10).groups.map { ($0.id, $0) })
        XCTAssertEqual(groups.count, 3)

        let spotlight = try XCTUnwrap(groups["spotlight"])
        XCTAssertEqual(spotlight.processCount, 3)
        XCTAssertEqual(spotlight.percent, 6, accuracy: 0.001)
        XCTAssertEqual(spotlight.kind, .system)
        XCTAssertTrue(spotlight.isLocalizedName)

        let windowServer = try XCTUnwrap(groups["window-server"])
        XCTAssertEqual(windowServer.kind, .system)

        let web = try XCTUnwrap(groups["webkit"])
        XCTAssertEqual(web.processCount, 2)
        XCTAssertEqual(web.kind, .other)
    }

    func testSystemPathsAndCommandLineToolsAreClassified() {
        XCTAssertEqual(ProcessCPU.identity(forPath: "/usr/libexec/logd").kind, .system)
        XCTAssertEqual(ProcessCPU.identity(forPath: "/opt/homebrew/bin/node").kind, .other)
        XCTAssertEqual(ProcessCPU.identity(forPath: "/opt/homebrew/bin/node").name, "node")
        let finder = ProcessCPU.identity(forPath: "/System/Library/CoreServices/Finder.app/Contents/MacOS/Finder")
        XCTAssertEqual(finder.kind, .system)
        XCTAssertEqual(finder.bundlePath, "/System/Library/CoreServices/Finder.app")
        let mail = ProcessCPU.identity(forPath: "/System/Applications/Mail.app/Contents/MacOS/Mail")
        XCTAssertEqual(mail.kind, .app)
        XCTAssertEqual(mail.name, "Mail")
    }

    /// 真跑一次 ps：普通权限读不到的 root 进程（launchd、WindowServer）也要在里面。
    func testPsReadsRootProcesses() throws {
        let snapshot = try XCTUnwrap(ProcessCPU.read())
        XCTAssertGreaterThan(snapshot.processCount, 50)
        XCTAssertTrue(snapshot.groups.contains { $0.id == "/sbin/launchd" })
        XCTAssertTrue(snapshot.groups.contains { $0.id == "window-server" })
        XCTAssertEqual(snapshot.groups.reduce(0) { $0 + $1.processCount }, snapshot.processCount)
    }

    func testOnlyQuittableAppsShowQuitOnHover() throws {
        let row = ProcessRowView(frame: NSRect(x: 0, y: 0, width: 392, height: ProcessSection.rowHeight))
        let quit = try XCTUnwrap(row.subviews.compactMap { $0 as? PanelButton }.first)
        let app = ProcessCPU.group([sample(1, 80, "\(xcode)/Contents/MacOS/Xcode")], cores: 8).groups[0]
        row.update(app, shade: 1, quittable: true)
        XCTAssertTrue(quit.isHidden)
        row.setHovered(true)
        XCTAssertFalse(quit.isHidden)
        row.setHovered(false)
        XCTAssertTrue(quit.isHidden)

        let system = ProcessCPU.group([sample(2, 80, "/System/Library/PrivateFrameworks/SkyLight.framework/Resources/WindowServer")],
                                      cores: 8).groups[0]
        row.update(system, shade: 1, quittable: false)
        row.setHovered(true)
        XCTAssertTrue(quit.isHidden)
    }

    /// 「其余」只算同一次读数里前 5 名之外的进程，不拿整机占用去减，内核开销不会混进来。
    func testRestComesFromTheSameSnapshotAsTheTopFive() {
        let samples = (1...7).map { sample(Int32($0), Double(80 - $0 * 10), "/opt/tool\($0)") }
            + [sample(8, 0, "/opt/tool7")]
        let snapshot = ProcessCPU.group(samples, cores: 10)
        let ranking = ProcessSection.ranking(snapshot)
        XCTAssertEqual(ranking.top.map(\.id), (1...5).map { "/opt/tool\($0)" })
        XCTAssertEqual(ranking.restPercent, 3, accuracy: 0.001)
        XCTAssertEqual(ranking.restCount, 3)
        XCTAssertTrue(ProcessSection.ranking(nil).top.isEmpty)
    }

    func testLegendTruncatesOnlyLongNamesSoAllThreeFit() {
        XCTAssertEqual(ProcessSection.nameCap([100, 90, 60], budget: 260), .greatestFiniteMagnitude)
        let cap = ProcessSection.nameCap([100, 90, 60], budget: 220)
        XCTAssertEqual(cap, 80, accuracy: 0.001)
        XCTAssertEqual([100, 90, 60].map { min($0, cap) }.reduce(0, +), 220, accuracy: 0.001)
    }

    func testParenthesizedNamesWithoutPathAreCommandLineTools() {
        let identity = ProcessCPU.identity(forPath: "(xcodebuild)")
        XCTAssertEqual(identity.name, "xcodebuild")
        XCTAssertEqual(identity.kind, .other)
    }

    func testBarHoverFindsTheSegmentUnderThePointer() {
        let spans: [ClosedRange<CGFloat>?] = [0...40, 40...52, nil, nil, nil, 52...70]
        XCTAssertEqual(ProcessSection.segmentIndex(at: 10, spans: spans), 0)
        XCTAssertEqual(ProcessSection.segmentIndex(at: 45, spans: spans), 1)
        XCTAssertEqual(ProcessSection.segmentIndex(at: 60, spans: spans), 5)
        XCTAssertNil(ProcessSection.segmentIndex(at: 200, spans: spans))
    }

    func testPercentTextNeverRoundsBusyProcessesToZero() {
        XCTAssertEqual(ProcessRowView.percentText(0), "0%")
        XCTAssertEqual(ProcessRowView.percentText(0.3), "<1%")
        XCTAssertEqual(ProcessRowView.percentText(0.6), "1%")
        XCTAssertEqual(ProcessRowView.percentText(28.75), "29%")
    }

    func testProcessSectionClearsIconCacheWhenDeactivated() {
        ProcessRowView.clearIconCache()
        let row = ProcessRowView(frame: NSRect(x: 0, y: 0, width: 392, height: ProcessSection.rowHeight))
        let bundle = Bundle.main.bundlePath
        let app = ProcessCPU.group([sample(1, 50, "\(bundle)/Contents/MacOS/Fanito")], cores: 8).groups[0]
        row.update(app, shade: 1, quittable: false)
        XCTAssertGreaterThan(ProcessRowView.cachedIconCount, 0)

        let defaults = UserDefaults(suiteName: "com.seaony.FanitoTests.processIcons")!
        defer { defaults.removePersistentDomain(forName: "com.seaony.FanitoTests.processIcons") }
        let monitor = SystemMonitor(defaults: defaults, historyURL: nil)
        defer { monitor.stop() }
        let section = ProcessSection(monitor: monitor)
        section.refresh(active: true)
        section.refresh(active: false)
        XCTAssertEqual(ProcessRowView.cachedIconCount, 0, "关闭面板后应清空应用图标缓存")
    }

    private func sample(_ pid: Int32, _ percent: Double, _ path: String) -> ProcessCPU.Sample {
        ProcessCPU.Sample(pid: pid, percent: percent, path: path)
    }
}
