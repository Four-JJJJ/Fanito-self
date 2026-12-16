import IOKit
import XCTest
@testable import Fanito

final class SMCKeyEnumerationTests: XCTestCase {
    private struct FakeKey {
        let name: String
        let type: String
        let bytes: [UInt8]
    }

    /// 假 SMC：#KEY 给总数，命令 8 按序号返回键名，命令 9/5 返回类型和字节；记录收到的命令确认全程只读。
    private final class FakeSMC {
        let keys: [FakeKey]
        var commands: [UInt8] = []
        /// 对指定序号的 readIndex 返回该错误码（只触发一次）
        var indexFailure: (index: UInt32, status: kern_return_t)?
        init(keys: [FakeKey]) { self.keys = keys }

        private func code(_ name: String) -> UInt32 { SMCSensorReader.fourCharacterCode(name)! }

        func reader() -> SMCSensorReader {
            SMCSensorReader(probes: .init(
                uptime: { 0 },
                open: { 1 },
                close: { _ in },
                call: { _, input, output in
                    self.commands.append(input.data8)
                    let all = [FakeKey(name: "#KEY", type: "ui32", bytes: [0, 0, 0, UInt8(self.keys.count)])] + self.keys
                    switch input.data8 {
                    case 8:
                        if let failure = self.indexFailure, failure.index == input.data32 {
                            self.indexFailure = nil
                            return failure.status
                        }
                        guard Int(input.data32) < self.keys.count else { output.result = 0x84; return kIOReturnSuccess }
                        output.key = self.code(self.keys[Int(input.data32)].name)
                    case 9, 5:
                        guard let key = all.first(where: { self.code($0.name) == input.key }) else {
                            output.result = 0x84
                            return kIOReturnSuccess
                        }
                        if input.data8 == 9 {
                            output.keyInfo.dataType = self.code(key.type)
                            output.keyInfo.dataSize = UInt32(key.bytes.count)
                        } else {
                            withUnsafeMutableBytes(of: &output.bytes) { $0.copyBytes(from: key.bytes) }
                        }
                    default:
                        return kIOReturnUnsupported
                    }
                    return kIOReturnSuccess
                }
            ))
        }
    }

    func testEnumeratesAndDecodesOnlyRequestedKeys() throws {
        let smc = FakeSMC(keys: [
            FakeKey(name: "Tp01", type: "flt ", bytes: [0x00, 0x00, 0x0c, 0x42]), // 35
            FakeKey(name: "TB0T", type: "sp78", bytes: [0x1e, 0x80]),             // 30.5
            FakeKey(name: "F0Ac", type: "fpe2", bytes: [0x21, 0x98]),             // 2150
            FakeKey(name: "PSTR", type: "xyz?", bytes: [0xde, 0xad]),             // 未知类型
            FakeKey(name: "ACID", type: "ui8 ", bytes: [7])                       // 不在白名单
        ])
        let result = try XCTUnwrap(smc.reader().enumerateKeys { name in
            "TFP".contains(name.first!) || name == "#KEY"
        })
        XCTAssertEqual(result.total, 5)
        let byName = Dictionary(uniqueKeysWithValues: result.keys.map { ($0.name, $0) })
        XCTAssertEqual(Set(byName.keys), ["Tp01", "TB0T", "F0Ac", "PSTR"])
        XCTAssertEqual(byName["Tp01"]?.value, 35)
        XCTAssertEqual(byName["TB0T"]?.value, 30.5)
        XCTAssertEqual(byName["F0Ac"]?.value, 2150)
        XCTAssertNil(byName["PSTR"]?.value)
        XCTAssertEqual(byName["PSTR"]?.bytes, [0xde, 0xad])
        XCTAssertEqual(byName["Tp01"]?.type, "flt ")
        // 只用了读序号、读键信息、读字节三种命令，没有任何写命令
        XCTAssertTrue(Set(smc.commands).isSubset(of: [5, 8, 9]))
    }

    func testReportLineKeepsRawBytesWhenValueCannotBeDecoded() {
        let lines = DiagnosticsReport.formatKeys([
            .init(name: "PSTR", type: "xyz?", bytes: [0xde, 0xad], value: nil),
            .init(name: "Tp01", type: "flt ", bytes: [0, 0, 0x0c, 0x42], value: 35)
        ])
        XCTAssertEqual(lines[0], "PSTR  xyz?  2B  undecoded  [de ad]")
        XCTAssertEqual(lines[1], "Tp01  flt   4B  35.000  [00 00 0c 42]")
    }

    func testEnumerationFailsWhenKeyCountIsMissing() {
        let reader = SMCSensorReader(probes: .init(
            uptime: { 0 }, open: { 0 }, close: { _ in }, call: { _, _, _ in kIOReturnNotOpen }
        ))
        XCTAssertNil(reader.enumerateKeys { _ in true })
    }

    func testEnumerationMarksIncompleteWhenOneIndexReadTimesOut() throws {
        let smc = FakeSMC(keys: [
            FakeKey(name: "Tp01", type: "flt ", bytes: [0x00, 0x00, 0x0c, 0x42]),
            FakeKey(name: "Tp02", type: "flt ", bytes: [0x00, 0x00, 0x0c, 0x42]),
            FakeKey(name: "Tp03", type: "flt ", bytes: [0x00, 0x00, 0x0c, 0x42])
        ])
        smc.indexFailure = (1, kIOReturnTimeout)
        let result = try XCTUnwrap(smc.reader().enumerateKeys { _ in true })
        XCTAssertFalse(result.isComplete)
        XCTAssertEqual(result.indexFailures, 1)
        XCTAssertNil(result.interruptedAt, "超时不算连接断开，后面的键照常读")
        XCTAssertEqual(Set(result.keys.map(\.name)), ["Tp01", "Tp03"])
        XCTAssertTrue(result.failureReasons[0].contains("0x\(String(UInt32(bitPattern: kIOReturnTimeout), radix: 16, uppercase: true))"))
    }

    func testEnumerationMarksInterruptedWhenConnectionDrops() throws {
        let smc = FakeSMC(keys: [
            FakeKey(name: "Tp01", type: "flt ", bytes: [0, 0, 0x0c, 0x42]),
            FakeKey(name: "Tp02", type: "flt ", bytes: [0, 0, 0x0c, 0x42]),
            FakeKey(name: "Tp03", type: "flt ", bytes: [0, 0, 0x0c, 0x42])
        ])
        smc.indexFailure = (1, kIOReturnNotOpen)
        let result = try XCTUnwrap(smc.reader().enumerateKeys { _ in true })
        XCTAssertFalse(result.isComplete)
        XCTAssertEqual(result.interruptedAt, 1)
        XCTAssertEqual(result.keys.map(\.name), ["Tp01"])
    }

    func testCompleteEnumerationIsMarkedComplete() throws {
        let smc = FakeSMC(keys: [FakeKey(name: "Tp01", type: "flt ", bytes: [0, 0, 0x0c, 0x42])])
        let result = try XCTUnwrap(smc.reader().enumerateKeys { _ in true })
        XCTAssertTrue(result.isComplete)
    }

    func testProbeDistinguishesValueMissingAndReadError() throws {
        let smc = FakeSMC(keys: [FakeKey(name: "Tp01", type: "flt ", bytes: [0x00, 0x00, 0x0c, 0x42])])
        let reader = smc.reader()
        guard case .value(let dump) = reader.probe(key: "Tp01") else { return XCTFail("应读到值") }
        XCTAssertEqual(dump.value, 35)
        XCTAssertEqual(reader.probe(key: "Tp99"), .missing)

        // keyInfo 通信失败：不能当成缺键
        let failing = SMCSensorReader(probes: .init(
            uptime: { 0 }, open: { 1 }, close: { _ in },
            call: { _, _, _ in kIOReturnTimeout }
        ))
        guard case .readError(let reason) = failing.probe(key: "Tp01") else { return XCTFail("应是读错误") }
        XCTAssertTrue(reason.contains("IOReturn"))
        XCTAssertTrue(Set(smc.commands).isSubset(of: [5, 8, 9]), "探测只读")
    }

    func testProbeReportsReadErrorWhenConnectionCannotOpen() {
        let reader = SMCSensorReader(probes: .init(
            uptime: { 0 }, open: { 0 }, close: { _ in }, call: { _, _, _ in kIOReturnNotOpen }
        ))
        XCTAssertEqual(reader.probe(key: "Tp01"), .readError("cannot open AppleSMC"))
    }
}
