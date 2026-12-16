import XCTest
@testable import Fanito

/// 启动时的两道保护：临时位置不注册控制服务、已有实例时不再抢风扇。
final class LaunchGuardTests: XCTestCase {
    func testTemporaryLocationsAreRecognized() {
        XCTAssertTrue(FanServiceManager.isTemporaryLocation(
            path: "/private/var/folders/xx/T/AppTranslocation/6F1B2C3D-0000-0000-0000-123456789ABC/d/Fanito.app",
            volumeIsReadOnly: true
        ))
        // DMG 挂载成只读卷
        XCTAssertTrue(FanServiceManager.isTemporaryLocation(path: "/Volumes/Fanito 1.2.0/Fanito.app", volumeIsReadOnly: true))
        for path in [
            "/Applications/Fanito.app",
            "/Users/someone/Applications/Fanito.app",
            "/Users/someone/code/Fanito/DerivedData/Build/Products/Debug/Fanito.app",
            "/Users/someone/Downloads/Fanito.app",
            // 外置盘上可写的「应用程序」文件夹
            "/Volumes/External/Applications/Fanito.app",
        ] {
            XCTAssertFalse(FanServiceManager.isTemporaryLocation(path: path, volumeIsReadOnly: false), path)
        }
    }

    func testOnlyAnEarlierInstanceMakesThisOneYield() {
        let early = SingleInstance.Candidate(pid: 500, launchDate: Date(timeIntervalSince1970: 1_000))
        let late = SingleInstance.Candidate(pid: 100, launchDate: Date(timeIntervalSince1970: 2_000))
        XCTAssertFalse(SingleInstance.shouldYield(own: late, others: []))
        XCTAssertFalse(SingleInstance.shouldYield(own: late, others: [late]), "自己不算别的实例")
        XCTAssertTrue(SingleInstance.shouldYield(own: late, others: [early]))
        // 两个同时启动：只有后启动的让位，不会两个都退出
        XCTAssertFalse(SingleInstance.shouldYield(own: early, others: [late]))
    }

    func testSimultaneousLaunchAndMissingDatesStillLeaveExactlyOneInstance() {
        let date = Date(timeIntervalSince1970: 1_000)
        let a = SingleInstance.Candidate(pid: 10, launchDate: date)
        let b = SingleInstance.Candidate(pid: 20, launchDate: date)
        XCTAssertNotEqual(SingleInstance.shouldYield(own: a, others: [b]), SingleInstance.shouldYield(own: b, others: [a]))
        // 别的实例读不到启动时间的按「早就在运行」处理
        let unknown = SingleInstance.Candidate(pid: 30, launchDate: nil)
        XCTAssertTrue(SingleInstance.shouldYield(own: a, others: [unknown]))
        // 自己读不到启动时间（终端直接执行的进程）按「现在」处理，不能当成最早而挤掉已知的实例
        XCTAssertTrue(SingleInstance.shouldYield(own: unknown, others: [a]))
        let future = SingleInstance.Candidate(pid: 50, launchDate: Date().addingTimeInterval(3_600))
        XCTAssertFalse(SingleInstance.shouldYield(own: unknown, others: [future]))
        let otherUnknown = SingleInstance.Candidate(pid: 40, launchDate: nil)
        XCTAssertNotEqual(SingleInstance.shouldYield(own: unknown, others: [otherUnknown]),
                          SingleInstance.shouldYield(own: otherUnknown, others: [unknown]))
    }

    // MARK: 临时位置实例的交接

    private func candidate(_ pid: pid_t, _ seconds: TimeInterval, temporary: Bool) -> SingleInstance.Candidate {
        .init(pid: pid, launchDate: Date(timeIntervalSince1970: seconds), isTemporary: temporary)
    }

    func testInstalledCopyAsksEarlierTemporaryInstancesToQuit() {
        let own = candidate(200, 2_000, temporary: false)
        let dmg = candidate(100, 1_000, temporary: true)
        let translocated = candidate(150, 1_500, temporary: true)
        XCTAssertEqual(SingleInstance.decide(own: own, others: [dmg]), .quitOthersThenProceed([dmg]))
        XCTAssertEqual(SingleInstance.decide(own: own, others: [dmg, translocated]),
                       .quitOthersThenProceed([dmg, translocated]))
        // 只有更早的才需要请它退出，更晚的临时实例自己会让位
        let laterTemporary = candidate(300, 3_000, temporary: true)
        XCTAssertEqual(SingleInstance.decide(own: own, others: [dmg, laterTemporary]), .quitOthersThenProceed([dmg]))
        XCTAssertEqual(SingleInstance.decide(own: own, others: [laterTemporary]), .proceed)
    }

    func testEarlierInstalledInstanceStillWinsOverTemporaryOnes() {
        let own = candidate(200, 2_000, temporary: false)
        let installed = candidate(100, 1_000, temporary: false)
        let dmg = candidate(50, 500, temporary: true)
        XCTAssertEqual(SingleInstance.decide(own: own, others: [installed]), .yield)
        // 有任何一个更早的正式位置实例，就不能去请别的实例退出
        XCTAssertEqual(SingleInstance.decide(own: own, others: [dmg, installed]), .yield)
    }

    func testTemporaryOwnCopyKeepsTheOriginalYieldRule() {
        let ownTemporary = candidate(200, 2_000, temporary: true)
        let installedEarlier = candidate(100, 1_000, temporary: false)
        let temporaryEarlier = candidate(100, 1_000, temporary: true)
        let installedLater = candidate(300, 3_000, temporary: false)
        XCTAssertEqual(SingleInstance.decide(own: ownTemporary, others: [installedEarlier]), .yield)
        XCTAssertEqual(SingleInstance.decide(own: ownTemporary, others: [temporaryEarlier]), .yield)
        // 更晚的正式实例会自己请临时实例退出，临时实例不主动退
        XCTAssertEqual(SingleInstance.decide(own: ownTemporary, others: [installedLater]), .proceed)
    }

    func testInstalledOnlyInstancesKeepTheOriginalRule() {
        let early = candidate(500, 1_000, temporary: false)
        let late = candidate(100, 2_000, temporary: false)
        XCTAssertEqual(SingleInstance.decide(own: late, others: [early]), .yield)
        XCTAssertEqual(SingleInstance.decide(own: early, others: [late]), .proceed)
        XCTAssertEqual(SingleInstance.decide(own: late, others: []), .proceed)
        XCTAssertEqual(SingleInstance.decide(own: late, others: [late]), .proceed)
    }

    @MainActor
    func testQuitWaitCoversTheSlowestHandBack() {
        XCTAssertGreaterThan(SingleInstance.quitWaitTimeout, FanController.quitHandBackTimeout)
    }
}
