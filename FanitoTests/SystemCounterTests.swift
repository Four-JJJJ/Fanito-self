import Darwin
import XCTest
@testable import Fanito

final class SystemCounterTests: XCTestCase {
    func testCPUAndMemorySamplingDoesNotAccumulateHostReferences() async {
        let sampler = PeripheralReader()
        sampler.checkHostReferences()
    }

    func testDiskRateDistinguishesIdleFromMissingDirection() {
        var counters = SystemSampler.DiskCounters()
        let services: [UInt64: UInt32] = [1: 10]
        let baseline = counters.sample(services, at: 1) { _ in ["Bytes (Read)": 20, "Bytes (Write)": 40] }
        XCTAssertFalse(baseline.hasReadRate || baseline.hasWriteRate)
        let idle = counters.sample(services, at: 2) { _ in ["Bytes (Read)": 20] }
        XCTAssertTrue(idle.hasReadRate)
        XCTAssertEqual(idle.readBytesPerSecond, 0)
        XCTAssertFalse(idle.hasWriteRate)
        let recovered = counters.sample(services, at: 3) { _ in ["Bytes (Write)": 50] }
        XCTAssertTrue(recovered.hasWriteRate)
        XCTAssertEqual(recovered.writeBytesPerSecond, 5)
    }

    func testDiskRecoveryUsesLastValidReadingOfEachDevice() {
        var counters = SystemSampler.DiskCounters()
        var services: [UInt64: UInt32] = [1: 10, 2: 20]
        var values: [UInt32: [String: NSNumber]] = [
            10: ["Bytes (Read)": 10_000_000_000, "Bytes (Write)": 200],
            20: ["Bytes (Read)": 250, "Bytes (Write)": 500],
        ]
        func sample(_ time: TimeInterval) -> DiskActivity {
            counters.sample(services, at: time) { values[$0] }
        }
        XCTAssertEqual(sample(0).readBytesPerSecond, 0)
        values[10] = nil
        values[20] = ["Bytes (Read)": 350, "Bytes (Write)": 540]
        let gap = sample(1)
        XCTAssertEqual(gap.readBytesPerSecond, 100)
        XCTAssertEqual(gap.writeBytesPerSecond, 40)

        // 设备 1 换了服务句柄，设备 2 拔出，刚插入的设备 3 只应建立基线。
        services = [1: 11, 3: 30]
        counters.retainDevices(in: services)
        values[11] = ["Bytes (Read)": 10_002_000_000, "Bytes (Write)": 250]
        values[30] = ["Bytes (Read)": 70_000_000, "Bytes (Write)": 800]
        let resumed = sample(2)
        XCTAssertEqual(resumed.readBytesPerSecond, 1_000_000)
        XCTAssertEqual(resumed.writeBytesPerSecond, 25)

        services[2] = 20
        values[20] = ["Bytes (Read)": 500_000, "Bytes (Write)": 1_000]
        values[11] = ["Bytes (Read)": 5, "Bytes (Write)": 300]
        let reset = sample(3)
        XCTAssertEqual(reset.readBytesPerSecond, 0)
        XCTAssertEqual(reset.writeBytesPerSecond, 50)

        values[11] = ["Bytes (Read)": 105]
        XCTAssertEqual(sample(4).readBytesPerSecond, 100)
        values[11] = ["Bytes (Read)": 205, "Bytes (Write)": 400]
        XCTAssertEqual(sample(5).writeBytesPerSecond, 50)
    }
}

private extension PeripheralReader {
    // 连续读取期间不让出执行权，缩短其他线程影响进程级引用计数的窗口。
    func checkHostReferences() {
        let port = mach_host_self()
        defer { mach_port_deallocate(mach_task_self_, port) }
        func references() -> mach_port_urefs_t {
            var count: mach_port_urefs_t = 0
            let result = mach_port_get_refs(mach_task_self_, port, mach_port_right_t(MACH_PORT_RIGHT_SEND), &count)
            XCTAssertEqual(result, KERN_SUCCESS)
            return count
        }
        _ = sampleCPU()
        _ = sampleMemory()
        let before = references()
        for _ in 0..<20 {
            _ = sampleCPU()
            _ = sampleMemory()
        }
        XCTAssertEqual(references(), before)
    }
}
