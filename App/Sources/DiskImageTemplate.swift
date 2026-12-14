import Darwin
import CryptoKit
import Foundation

struct DiskImageTemplate {
    let capacity: UInt64
    let digest: String
    let label: String

    static let home = DiskImageTemplate(
        capacity: 80 << 30, digest: "91e8e135a20ae4bb730ae5a831ea5e8acb7c1d8d41f240b5d65858eb53232c93",
        label: "SteamOS-Benutzerdatenträger"
    )
    static let root = DiskImageTemplate(
        capacity: 12 << 30, digest: "658bbfc130cf8afc2487e0e7ea5bfcf68a423424110289f1c4a3652d3d8579ac",
        label: "SteamOS-Systemdatenträger"
    )
    private static let templateMagic = Data("STAHOME1".utf8)

    // Call while holding GuestLock for the project directory.
    func prepare(at url: URL, from template: URL) throws {
        var info = stat()
        if lstat(url.path, &info) == 0 {
            guard (info.st_mode & S_IFMT) == S_IFREG, info.st_size == Int64(capacity) else {
                throw BootFailure("Der \(label) erfordert eine reguläre Datei mit \(capacity >> 30) GiB.")
            }
            return
        }
        guard errno == ENOENT else {
            throw BootFailure("Der \(label) konnte nicht geprüft werden.")
        }

        let contents = try Data(contentsOf: template, options: .mappedIfSafe)
        let invalidTemplate = BootFailure("Die Vorlage für den \(label) ist beschädigt.")
        guard (16...32 * 1024 * 1024).contains(contents.count),
              SHA256.hash(data: contents).map({ String(format: "%02x", $0) }).joined() == digest,
              contents.prefix(8) == Self.templateMagic,
              Self.read(contents, at: 8, as: UInt64.self) == capacity else {
            throw invalidTemplate
        }

        let temporary = url.deletingLastPathComponent().appending(path: ".Disk-\(UUID().uuidString).raw")
        let fd = open(temporary.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, S_IRUSR | S_IWUSR)
        guard fd >= 0 else {
            throw BootFailure("Der \(label) konnte nicht angelegt werden.")
        }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? FileManager.default.removeItem(at: temporary) }
        var cursor = 16
        var end: UInt64 = 0
        while cursor < contents.count {
            guard contents.count - cursor >= 12 else { throw invalidTemplate }
            let offset = Self.read(contents, at: cursor, as: UInt64.self)
            let length = Int(Self.read(contents, at: cursor + 8, as: UInt32.self))
            cursor += 12
            guard (1...1024 * 1024).contains(length), length <= contents.count - cursor,
                  offset >= end, offset <= capacity - UInt64(length) else { throw invalidTemplate }
            try handle.seek(toOffset: offset)
            try handle.write(contentsOf: contents[cursor..<cursor + length])
            end = offset + UInt64(length)
            cursor += length
        }
        try handle.truncate(atOffset: capacity)
        try handle.synchronize()
        try handle.close()
        try FileManager.default.moveItem(at: temporary, to: url)
    }

    private static func read<T: FixedWidthInteger>(_ data: Data, at offset: Int, as type: T.Type) -> T {
        data.withUnsafeBytes { T(littleEndian: $0.loadUnaligned(fromByteOffset: offset, as: type)) }
    }
}
