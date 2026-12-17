import Foundation
import IOKit

nonisolated final class SMCSensorReader {
    private enum Command: UInt8 {
        case kernelIndex = 2
        case readBytes = 5
        case readIndex = 8
        case readKeyInfo = 9
    }

    struct KeyData {
        typealias Bytes = (
            UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8,
            UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8,
            UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8,
            UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8
        )

        struct Version {
            var major: UInt8 = 0
            var minor: UInt8 = 0
            var build: UInt8 = 0
            var reserved: UInt8 = 0
            var release: UInt16 = 0
        }

        struct LimitData {
            var version: UInt16 = 0
            var length: UInt16 = 0
            var cpuLimit: UInt32 = 0
            var gpuLimit: UInt32 = 0
            var memoryLimit: UInt32 = 0
        }

        struct KeyInfo {
            var dataSize: IOByteCount32 = 0
            var dataType: UInt32 = 0
            var dataAttributes: UInt8 = 0
        }

        var key: UInt32 = 0
        var version = Version()
        var limitData = LimitData()
        var keyInfo = KeyInfo()
        var padding: UInt16 = 0
        var result: UInt8 = 0
        var status: UInt8 = 0
        var data8: UInt8 = 0
        var data32: UInt32 = 0
        var bytes: Bytes = (
            0, 0, 0, 0, 0, 0, 0, 0,
            0, 0, 0, 0, 0, 0, 0, 0,
            0, 0, 0, 0, 0, 0, 0, 0,
            0, 0, 0, 0, 0, 0, 0, 0
        )
    }

    private struct CachedKeyInfo {
        let dataSize: IOByteCount32
        let dataType: UInt32
        let typeName: String
    }

    private enum DataTypeCode {
        static let ui8: UInt32  = 0x7569_3820 // "ui8 "
        static let ui16: UInt32 = 0x7569_3136 // "ui16"
        static let ui32: UInt32 = 0x7569_3332 // "ui32"
        static let sp1e: UInt32 = 0x7370_3165 // "sp1e"
        static let sp3c: UInt32 = 0x7370_3363 // "sp3c"
        static let sp4b: UInt32 = 0x7370_3462 // "sp4b"
        static let sp5a: UInt32 = 0x7370_3561 // "sp5a"
        static let sp69: UInt32 = 0x7370_3639 // "sp69"
        static let sp78: UInt32 = 0x7370_3738 // "sp78"
        static let sp87: UInt32 = 0x7370_3837 // "sp87"
        static let sp96: UInt32 = 0x7370_3936 // "sp96"
        static let spa5: UInt32 = 0x7370_6135 // "spa5"
        static let spb4: UInt32 = 0x7370_6234 // "spb4"
        static let spf0: UInt32 = 0x7370_6630 // "spf0"
        static let fpe2: UInt32 = 0x6670_6532 // "fpe2"
        static let flt: UInt32  = 0x666c_7420 // "flt "
        static let ioft: UInt32 = 0x696f_6674 // "ioft"
    }

    private static let smcKeyNotFoundResult: UInt8 = 0x84
    /// 核心风扇计数/转速键不永久记为不存在，避免睡眠唤醒瞬态误判
    private static let coreFanKeys: Set<UInt32> = {
        var keys: Set<UInt32> = [0x464e_756d] // "FNum"
        for i in 0..<8 {
            keys.insert(fanKeyCode(index: i, third: UInt8(ascii: "A"), fourth: UInt8(ascii: "c")))
        }
        return keys
    }()

    /// 故障测试使用独立的假连接，不能打开或关闭实际 SMC 端口。
    struct Probes {
        let uptime: () -> TimeInterval
        let open: () -> io_connect_t
        let close: (io_connect_t) -> Void
        let call: (io_connect_t, KeyData, inout KeyData) -> kern_return_t
        var outputSize: ((KeyData) -> Int)? = nil
    }

    private let probes: Probes?
    private var connection: io_connect_t = 0
    private var retryAfter: TimeInterval = 0
    /// 每个 SMC 键的 dataSize/dataType 是固件常量，缓存后省掉一半内核调用
    private var keyInfoCache: [UInt32: CachedKeyInfo] = [:]
    /// 固件返回 kSMCKeyNotFound (0x84) 的键暂记为不存在（值为记录时刻），隔一阵再试：
    /// 开机和唤醒时 SMC 可能瞬时报 0x84，不能整个会话都拉黑
    private var missingKeys: [UInt32: TimeInterval] = [:]
    static let missingKeyRetryInterval: TimeInterval = 60
    /// 元数据已确认的键不能因后续的短暂失联被判成不存在。
    private var knownKeys: Set<UInt32> = []

    init(probes: Probes? = nil) {
        self.probes = probes
    }

    private var uptime: TimeInterval { probes?.uptime() ?? ProcessInfo.processInfo.systemUptime }

    private func openConnection() -> io_connect_t {
        if let probes { return probes.open() }
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSMC"))
        guard service != 0 else { return 0 }
        defer { IOObjectRelease(service) }
        var port: io_connect_t = 0
        guard IOServiceOpen(service, mach_task_self_, 0, &port) == kIOReturnSuccess else { return 0 }
        return port
    }

    private func closeConnection() {
        guard connection != 0 else { return }
        if let probes { probes.close(connection) } else { IOServiceClose(connection) }
        connection = 0
    }

    deinit { closeConnection() }

    static func fourCharacterCode(_ string: String) -> UInt32? {
        let utf8 = string.utf8
        if utf8.count == 10, string.hasPrefix("0x") { return UInt32(string.dropFirst(2), radix: 16) }
        guard utf8.count == 4 else { return nil }
        var code: UInt32 = 0
        for byte in utf8 {
            code = (code << 8) | UInt32(byte)
        }
        return code
    }

    static func fanKeyCode(index: Int, third: UInt8, fourth: UInt8) -> UInt32 {
        (UInt32(UInt8(ascii: "F")) << 24)
            | (UInt32(UInt8(ascii: "0") + UInt8(index)) << 16)
            | (UInt32(third) << 8)
            | UInt32(fourth)
    }

    func value(for key: String) -> Double? {
        guard let keyCode = Self.fourCharacterCode(key) else { return nil }
        return value(forKeyCode: keyCode)
    }

    func value(forKeyCode keyCode: UInt32) -> Double? {
        reading(forKeyCode: keyCode).value
    }

    func reading(
        forKeyCode keyCode: UInt32, accepting: (String, Int) -> Bool = { _, _ in true }
    ) -> (capability: KeyCapability, value: Double?) {
        if let since = missingKeys[keyCode] {
            guard uptime - since >= Self.missingKeyRetryInterval else { return (.absent, nil) }
            missingKeys.removeValue(forKey: keyCode)
        }
        guard ensureConnection() else { return (knownKeys.contains(keyCode) ? .present : .unknown, nil) }

        if let cached = keyInfoCache[keyCode] {
            guard accepting(cached.typeName, Int(cached.dataSize)) else { return (.present, nil) }
            if let decoded = readBytes(keyCode: keyCode, info: cached) {
                return (.present, decoded)
            }
            guard connection != 0 else { return (.present, nil) }
            // 罕见情况下缓存失效，清掉重查一次 keyInfo
            keyInfoCache.removeValue(forKey: keyCode)
        }

        switch fetchKeyInfo(keyCode: keyCode) {
        case .success(let info):
            keyInfoCache[keyCode] = info
            guard accepting(info.typeName, Int(info.dataSize)) else { return (.present, nil) }
            return (.present, readBytes(keyCode: keyCode, info: info))
        case .failure(.notFound):
            return (.absent, nil)
        case .failure(.reason):
            return (knownKeys.contains(keyCode) ? .present : .unknown, nil)
        }
    }

    /// 一轮会读几十个键，端口不可用时不要逐键重开。
    private func ensureConnection() -> Bool {
        if connection == 0 {
            guard uptime >= retryAfter else { return false }
            connection = openConnection()
            guard connection != 0 else {
                retryAfter = uptime + 1
                return false
            }
        }
        return true
    }

    /// 诊断导出用：一个 SMC 键的类型、原始字节和解码值。
    struct KeyDump: Equatable {
        let name: String
        let type: String
        let bytes: [UInt8]
        let value: Double?
    }

    /// 枚举结果：除键列表外记录是否完整，失败时不能据此断言某个键不存在。
    struct Enumeration {
        let total: Int
        let keys: [KeyDump]
        /// readIndex 失败的序号数（通信错误或 SMC 返回非零结果）
        var indexFailures = 0
        /// 失败原因（去重，按出现顺序）
        var failureReasons: [String] = []
        /// 连接中途断开时停在的序号
        var interruptedAt: Int?
        var isComplete: Bool { indexFailures == 0 && interruptedAt == nil }
    }

    /// 只读枚举 SMC 键：先读 `#KEY` 得总数，再按序号取键名，只读取 `include` 接受的键。
    func enumerateKeys(
        readValue: (String, String) -> Bool = { _, _ in true },
        include: (String) -> Bool
    ) -> Enumeration? {
        guard let count = value(for: "#KEY"), let total = Int(exactly: count),
              (1..<20_000).contains(total), ensureConnection() else { return nil }
        var dumps: [KeyDump] = []
        var failures = 0
        var reasons: [String] = []
        var interruptedAt: Int?
        func fail(_ reason: String) {
            failures += 1
            if !reasons.contains(reason) { reasons.append(reason) }
        }
        for index in 0..<total {
            var input = KeyData()
            var output = KeyData()
            input.data8 = Command.readIndex.rawValue
            input.data32 = UInt32(index)
            let status = call(&input, output: &output)
            guard status == kIOReturnSuccess else {
                fail(Self.describe(status))
                if connection == 0 {
                    interruptedAt = index
                    break
                }
                continue
            }
            guard output.result == 0 else {
                fail(String(format: "SMC result 0x%02X", output.result))
                continue
            }
            let name = Self.identifier(output.key)
            guard include(name) else { continue }
            let code = output.key
            let info = keyInfoCache[code] ?? readKeyInfo(keyCode: code)
            guard let info else {
                dumps.append(KeyDump(name: name, type: "?", bytes: [], value: nil))
                continue
            }
            keyInfoCache[code] = info
            if readValue(name, info.typeName) {
                dumps.append(dump(name: name, code: code, info: info))
            } else {
                dumps.append(KeyDump(name: name, type: info.typeName, bytes: [], value: nil))
            }
        }
        return Enumeration(total: total, keys: dumps, indexFailures: failures, failureReasons: reasons, interruptedAt: interruptedAt)
    }

    /// 读字节并解码成 KeyDump；读失败时 bytes 为空。
    private func dump(name: String, code: UInt32, info: CachedKeyInfo) -> KeyDump {
        var read = KeyData()
        var result = KeyData()
        read.key = code
        read.keyInfo.dataSize = info.dataSize
        read.data8 = Command.readBytes.rawValue
        let type = info.typeName
        guard call(&read, output: &result) == kIOReturnSuccess, result.result == 0 else {
            return KeyDump(name: name, type: type, bytes: [], value: nil)
        }
        let size = Int(info.dataSize)
        let (bytes, decoded) = withUnsafeBytes(of: &result.bytes) { raw in
            (Array(raw.prefix(size)), Self.decode(raw, size: size, type: info.dataType))
        }
        return KeyDump(name: name, type: type, bytes: bytes, value: decoded)
    }

    /// 单键只读探测的三态：读到值、固件明确说没有这个键（0x84）、通信或读取出错。
    enum KeyProbe: Equatable {
        case value(KeyDump)
        case missing
        case readError(String)
    }

    private static func describe(_ status: kern_return_t) -> String {
        String(format: "IOReturn 0x%08X", UInt32(bitPattern: status))
    }

    /// 诊断用：只读探测一个键，不看「暂记不存在」缓存，每次都真问一遍 SMC。
    func probe(key: String) -> KeyProbe {
        guard let code = Self.fourCharacterCode(key) else { return .readError("invalid key name") }
        guard ensureConnection() else { return .readError("cannot open AppleSMC") }
        let info: CachedKeyInfo
        if let cached = keyInfoCache[code] {
            info = cached
        } else {
            switch fetchKeyInfo(keyCode: code) {
            case .success(let fetched):
                keyInfoCache[code] = fetched
                info = fetched
            case .failure(.notFound):
                return .missing
            case .failure(.reason(let reason)):
                return .readError(reason)
            }
        }
        let result = dump(name: key, code: code, info: info)
        if result.bytes.isEmpty { return .readError("keyInfo ok but reading bytes failed") }
        return .value(result)
    }

    /// 四字符代码转字符串；含不可打印字符时返回 nil。
    static func keyName(_ code: UInt32) -> String? {
        let bytes = [24, 16, 8, 0].map { UInt8((code >> $0) & 0xff) }
        guard bytes.allSatisfy({ $0 >= 0x20 && $0 < 0x7f }) else { return nil }
        return String(decoding: bytes, as: UTF8.self)
    }

    private static func identifier(_ code: UInt32) -> String {
        keyName(code) ?? String(format: "0x%08X", code)
    }

    private enum KeyInfoFailure: Error {
        case notFound
        case reason(String)
    }

    private func readKeyInfo(keyCode: UInt32) -> CachedKeyInfo? {
        if case .success(let info) = fetchKeyInfo(keyCode: keyCode) { return info }
        return nil
    }

    private func fetchKeyInfo(keyCode: UInt32) -> Result<CachedKeyInfo, KeyInfoFailure> {
        var input = KeyData()
        var output = KeyData()
        input.key = keyCode
        input.data8 = Command.readKeyInfo.rawValue
        let status = call(&input, output: &output)
        guard status == kIOReturnSuccess else { return .failure(.reason(Self.describe(status))) }
        if output.result == Self.smcKeyNotFoundResult {
            guard !knownKeys.contains(keyCode) else { return .failure(.reason("known key unavailable")) }
            if !Self.coreFanKeys.contains(keyCode) {
                missingKeys[keyCode] = uptime
            }
            return .failure(.notFound)
        }
        guard output.result == 0 else { return .failure(.reason(String(format: "SMC result 0x%02X", output.result))) }
        let size = Int(output.keyInfo.dataSize)
        guard size > 0, size <= 32 else { return .failure(.reason("bad data size \(size)")) }
        knownKeys.insert(keyCode)
        missingKeys.removeValue(forKey: keyCode)
        return .success(CachedKeyInfo(dataSize: output.keyInfo.dataSize, dataType: output.keyInfo.dataType,
                                      typeName: Self.identifier(output.keyInfo.dataType)))
    }

    private func readBytes(keyCode: UInt32, info: CachedKeyInfo) -> Double? {
        var input = KeyData()
        var output = KeyData()
        input.key = keyCode
        input.keyInfo.dataSize = info.dataSize
        input.data8 = Command.readBytes.rawValue
        guard call(&input, output: &output) == kIOReturnSuccess, output.result == 0 else { return nil }

        let size = Int(info.dataSize)
        return withUnsafeBytes(of: &output.bytes) { raw in
            Self.decode(raw, size: size, type: info.dataType)
        }
    }

    static func decode(bytes: [UInt8], type: String) -> Double? {
        guard let code = fourCharacterCode(type) else { return nil }
        return bytes.withUnsafeBytes { decode($0, size: bytes.count, type: code) }
    }

    private static func decode(_ raw: UnsafeRawBufferPointer, size: Int, type: UInt32) -> Double? {
        guard size > 0, size <= raw.count else { return nil }
        // 三字符类型既有尾空格也有尾 NUL，原始类型仍用于导出。
        switch type & 0xff == 0 ? type | 0x20 : type {
        case DataTypeCode.ui8 where size == 1:
            return Double(raw[0])
        case DataTypeCode.ui16 where size == 2:
            return Double(unsigned16(raw))
        case DataTypeCode.ui32 where size == 4:
            return Double(unsigned32(raw))
        case DataTypeCode.sp1e where size == 2:
            return Double(signed16(raw)) / 16_384
        case DataTypeCode.sp3c where size == 2:
            return Double(signed16(raw)) / 4_096
        case DataTypeCode.sp4b where size == 2:
            return Double(signed16(raw)) / 2_048
        case DataTypeCode.sp5a where size == 2:
            return Double(signed16(raw)) / 1_024
        case DataTypeCode.sp69 where size == 2:
            return Double(signed16(raw)) / 512
        case DataTypeCode.sp78 where size == 2:
            return Double(signed16(raw)) / 256
        case DataTypeCode.sp87 where size == 2:
            return Double(signed16(raw)) / 128
        case DataTypeCode.sp96 where size == 2:
            return Double(signed16(raw)) / 64
        case DataTypeCode.spa5 where size == 2:
            return Double(signed16(raw)) / 32
        case DataTypeCode.spb4 where size == 2:
            return Double(signed16(raw)) / 16
        case DataTypeCode.spf0 where size == 2:
            return Double(signed16(raw))
        case DataTypeCode.fpe2 where size == 2:
            return Double(unsigned16(raw)) / 4
        case DataTypeCode.flt where size == 4:
            let value = raw.loadUnaligned(as: Float.self)
            return value.isFinite ? Double(value) : nil
        case DataTypeCode.ioft where size == 8:
            // 48.16 定点，本机字节序
            return Double(raw.loadUnaligned(as: UInt64.self)) / 65_536
        default:
            return fixedPoint(type: type, raw: raw, size: size)
        }
    }

    /// 通用 `spXY`（有符号）和 `fpXY`（无符号）：X 是整数位、Y 是小数位（十六进制），
    /// 位数加起来对不上 16 位的类型码不猜，返回 nil
    private static func fixedPoint(type: UInt32, raw: UnsafeRawBufferPointer, size: Int) -> Double? {
        guard size == 2, let name = keyName(type) else { return nil }
        let code = Array(name)
        guard let integer = Int(String(code[2]), radix: 16),
              let fraction = Int(String(code[3]), radix: 16) else { return nil }
        let scale = Double(1 << fraction)
        switch String(code[0...1]) {
        case "sp" where integer + fraction == 15:
            return Double(signed16(raw)) / scale
        case "fp" where integer + fraction == 16:
            return Double(unsigned16(raw)) / scale
        default:
            return nil
        }
    }

    private func call(_ input: inout KeyData, output: inout KeyData) -> kern_return_t {
        var outputSize = probes?.outputSize?(input) ?? MemoryLayout<KeyData>.stride
        let result = probes?.call(connection, input, &output) ?? IOConnectCallStructMethod(
            connection, UInt32(Command.kernelIndex.rawValue), &input, MemoryLayout<KeyData>.stride, &output, &outputSize
        )
        switch result {
        case kIOReturnSuccess where outputSize != MemoryLayout<KeyData>.stride:
            return kIOReturnBadArgument
        case MACH_SEND_INVALID_DEST, MACH_SEND_INVALID_RIGHT, MIG_SERVER_DIED,
             kIOReturnNoDevice, kIOReturnNotOpen, kIOReturnNotAttached, kIOReturnOffline:
            closeConnection()
            retryAfter = uptime + 1
            keyInfoCache.removeAll(keepingCapacity: true)
            missingKeys.removeAll(keepingCapacity: true)
        default:
            break
        }
        return result
    }

    private static func unsigned16(_ raw: UnsafeRawBufferPointer) -> UInt16 {
        (UInt16(raw[0]) << 8) | UInt16(raw[1])
    }

    /// The `sp*` SMC types are signed fixed-point; reading them as unsigned turns a
    /// negative reading into a very large positive one.
    private static func signed16(_ raw: UnsafeRawBufferPointer) -> Int16 {
        Int16(bitPattern: unsigned16(raw))
    }

    private static func unsigned32(_ raw: UnsafeRawBufferPointer) -> UInt32 {
        (UInt32(raw[0]) << 24)
            | (UInt32(raw[1]) << 16)
            | (UInt32(raw[2]) << 8)
            | UInt32(raw[3])
    }
}
