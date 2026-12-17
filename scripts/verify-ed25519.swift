// 用已装版本内置的公钥验证更新签名，和用户机器上 Sparkle 的校验方式一致。
// 用法：swift scripts/verify-ed25519.swift <公钥 base64> <签名 base64> <文件> [只验前多少字节]
import CryptoKit
import Foundation

let arguments = CommandLine.arguments
guard arguments.count == 4 || arguments.count == 5,
      let keyData = Data(base64Encoded: arguments[1]),
      let signature = Data(base64Encoded: arguments[2]),
      var data = FileManager.default.contents(atPath: arguments[3])
else {
    FileHandle.standardError.write(Data("用法：verify-ed25519.swift <公钥> <签名> <文件> [长度]\n".utf8))
    exit(2)
}
// 签过名的 appcast 只对签名注释之前的那段内容签名
if arguments.count == 5 {
    guard let length = Int(arguments[4]), length > 0, length <= data.count else {
        FileHandle.standardError.write(Data("长度不对：\(arguments[4])\n".utf8))
        exit(2)
    }
    data = data.prefix(length)
}
guard let key = try? Curve25519.Signing.PublicKey(rawRepresentation: keyData) else {
    FileHandle.standardError.write(Data("公钥不是 32 字节的 Ed25519 公钥\n".utf8))
    exit(2)
}
exit(key.isValidSignature(signature, for: data) ? 0 : 1)
