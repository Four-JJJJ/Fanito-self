import Foundation

/// 服务写入失败的结构化原因，App 不用解析文案就能判断。
///
/// 旧服务的交还错误使用带标记的字符串，新回执直接包含此结构。
nonisolated struct HelperControlFailure: Codable, Equatable, Sendable {
    enum Code: String, Codable, Sendable {
        case smcConnectionFailed = "SMC_CONNECTION_FAILED"
        case smcOperationFailed = "SMC_OPERATION_FAILED"
        case smcInvalidValue = "SMC_INVALID_VALUE"
        case unlockTimeout = "UNLOCK_TIMEOUT"
        case modeKeyMissing = "MODE_KEY_MISSING"
        case invalidRequest = "INVALID_REQUEST"
        /// Mac 正在进入睡眠，风扇已交还 macOS；醒来前不接受写入。
        case systemSleeping = "SYSTEM_SLEEPING"
        /// 交还后读回仍在手动。
        case handBackRefused = "HAND_BACK_REFUSED"
    }

    static let marker = "fanito-failure-v1:"

    let code: Code
    /// 只允许四个字符的 SMC 键名，不放任何说明文字。
    let smcKey: String?
    let resultCode: Int32?
    let fanIndex: Int?
    var durationMS: Int?
    let operation: String?
    let stage: String?
    /// 服务给出的英文原因，仅用于显示，不上传。
    let message: String

    init(code: Code, smcKey: String? = nil, resultCode: Int32? = nil, fanIndex: Int? = nil,
         durationMS: Int? = nil, operation: String? = nil, stage: String? = nil, message: String) {
        self.code = code
        self.smcKey = smcKey.flatMap(Self.validKey)
        self.resultCode = resultCode
        self.fanIndex = fanIndex.flatMap { (0...7).contains($0) ? $0 : nil }
        self.durationMS = durationMS.map { min(max($0, 0), 600_000) }
        self.operation = operation
        self.stage = stage
        self.message = message
    }

    func encodedReply() -> String {
        guard let data = try? JSONEncoder().encode(self), let json = String(data: data, encoding: .utf8) else {
            return message
        }
        return Self.marker + json
    }

    /// 普通文本回复返回 nil。
    static func decode(reply: String) -> Self? {
        guard reply.hasPrefix(marker),
              let decoded = try? JSONDecoder().decode(Self.self, from: Data(reply.dropFirst(marker.count).utf8)) else {
            return nil
        }
        // 解码不会走 init 里的范围限制，这里重新过一遍。
        return Self(code: decoded.code, smcKey: decoded.smcKey, resultCode: decoded.resultCode,
                    fanIndex: decoded.fanIndex, durationMS: decoded.durationMS, operation: decoded.operation,
                    stage: decoded.stage, message: decoded.message)
    }

    private static func validKey(_ key: String) -> String? {
        key.range(of: "^[A-Za-z0-9! ]{4}$", options: .regularExpression) == nil ? nil : key
    }
}
