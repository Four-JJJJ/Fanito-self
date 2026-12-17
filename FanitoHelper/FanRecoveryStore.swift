import CryptoKit
import Darwin
import Foundation

private protocol BootRecord: Codable {
    var bootSession: UUID { get }
}

struct FanRecoveryRecord: BootRecord, Equatable, Sendable {
    let bootSession: UUID
    let fans: [Int]
    let mode: String
    let fingerprint: Data
}

private struct ProtectionRecord: BootRecord {
    let bootSession: UUID
    let code: String

    func validate() throws {
        guard code == "uncleanShutdown" || code == "protectionUnavailable" ||
                DecisionEvent.faultLabel(code) != "other" else { throw POSIXError(.EINVAL) }
    }
}

/// 仅硬件队列使用。凭据只授权交还，不能用上次的转速重新接管。
struct FanRecoveryStore: Sendable {
    let directory: URL
    let bootSession: UUID?
    let owner: uid_t
    private static let filename = "recovery.json"
    private static let faultFile = "protection.json"

    static var system: Self {
        var bytes = [UInt8](repeating: 0, count: 64)
        var size = bytes.count
        let result = sysctlbyname("kern.bootsessionuuid", &bytes, &size, nil, 0)
        let id = String(decoding: bytes.prefix(while: { $0 != 0 }), as: UTF8.self)
        return Self(directory: URL(fileURLWithPath: "/private/var/db/\(FanitoService.helperBundleID)"),
                    bootSession: result == 0 ? UUID(uuidString: id) : nil, owner: 0)
    }

    func prepare(targets: [Int: Float], mode: String) throws {
        guard let bootSession else { throw POSIXError(.EIO) }
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let digest = SHA256.hash(data: try encoder.encode(targets))
        let record = FanRecoveryRecord(bootSession: bootSession, fans: targets.keys.sorted(),
                                       mode: mode, fingerprint: Data(digest))
        try write(record, to: Self.filename)
    }

    func pending() throws -> FanRecoveryRecord? {
        guard let record = try read(FanRecoveryRecord.self, from: Self.filename) else { return nil }
        guard (1...FanControlTiming.maximumFanCount).contains(record.fans.count),
              record.fans == Array(0..<record.fans.count),
              ["F%dMd", "F%dmd", "FS! "].contains(record.mode),
              record.fingerprint.count == SHA256.byteCount else { throw POSIXError(.EINVAL) }
        return record
    }

    func clear() throws {
        try withDirectory { try remove(Self.filename, in: $0) }
    }

    // 交还成功只清写入凭据，保护原因保留至用户重新选定模式。
    func saveFault(_ code: String) throws {
        guard let bootSession else { throw POSIXError(.EIO) }
        let record = ProtectionRecord(bootSession: bootSession, code: code)
        try record.validate()
        try write(record, to: Self.faultFile)
    }

    func loadFault() throws -> String? {
        let record = try read(ProtectionRecord.self, from: Self.faultFile)
        try record?.validate()
        return record?.code
    }

    func clearFault() throws {
        try withDirectory { try remove(Self.faultFile, in: $0) }
    }

    private func write(_ record: some BootRecord, to name: String) throws {
        let data = try JSONEncoder().encode(record)
        try withDirectory { dir in
            // 新文件从创建时起即为 0600。写完整之前崩溃，原记录仍有效。
            let temporary = UUID().uuidString
            let fd = openat(dir, temporary, O_WRONLY | O_CLOEXEC | O_CREAT | O_EXCL, 0o600)
            guard fd >= 0 else { throw Self.fileError() }
            defer { unlinkat(dir, temporary, 0) }
            let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            try file.write(contentsOf: data)
            try file.close()
            guard renameat(dir, temporary, dir, name) == 0 else { throw Self.fileError() }
        }
    }

    private func read<Record: BootRecord>(_ type: Record.Type, from name: String) throws -> Record? {
        try withDirectory { dir in
            let fd = openat(dir, name, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
            if fd < 0, errno == ENOENT { return nil }
            guard fd >= 0 else { throw Self.fileError() }
            defer { close(fd) }
            var info = stat()
            guard fstat(fd, &info) == 0, info.st_uid == owner, info.st_nlink == 1,
                  info.st_mode & S_IFMT == S_IFREG, info.st_mode & 0o077 == 0,
                  info.st_size > 0, info.st_size <= 4096 else { throw POSIXError(.EPERM) }
            let file = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
            let record = try JSONDecoder().decode(type, from: file.readToEnd() ?? Data())
            guard let bootSession else { throw POSIXError(.EIO) }
            guard record.bootSession == bootSession else {
                try remove(name, in: dir)
                return nil
            }
            return record
        }
    }

    private func remove(_ name: String, in dir: Int32) throws {
        guard unlinkat(dir, name, 0) == 0 || errno == ENOENT else { throw Self.fileError() }
    }

    private func withDirectory<T>(_ body: (Int32) throws -> T) throws -> T {
        let path = directory.path
        guard mkdir(path, 0o700) == 0 || errno == EEXIST else { throw Self.fileError() }
        let fd = open(path, O_DIRECTORY | O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
        guard fd >= 0 else { throw Self.fileError() }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_uid == owner, info.st_mode & 0o077 == 0 else {
            throw POSIXError(.EPERM)
        }
        return try body(fd)
    }

    private static func fileError() -> POSIXError {
        POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
}
