import Darwin
import Foundation

// The guest maps this file through DAX. The host reads it into owned buffers with pread.
final class SharedFrameSlot: @unchecked Sendable {
    static let width = 1920
    static let height = 1200
    private static let pixelBytes = width * height * 4
    private static let controlBytes = 2 * 1_048_576
    private static let mappingBytes = 12 * 1_048_576
    let descriptor: Int32

    init() throws {
        let path = FileManager.default.temporaryDirectory
            .appending(path: "steaming-frame-\(UUID().uuidString)").path
        let fd = open(path, O_RDWR | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw PresenterFailure("Der gemeinsame Bildspeicher konnte nicht erstellt werden.") }

        var keepDescriptor = false
        defer { if !keepDescriptor { close(fd) } }
        guard unlink(path) == 0 else {
            throw PresenterFailure("Der gemeinsame Bildspeicher konnte nicht anonymisiert werden.")
        }
        var info = stat()
        guard ftruncate(fd, off_t(Self.mappingBytes)) == 0, fstat(fd, &info) == 0,
              info.st_mode & S_IFMT == S_IFREG, info.st_uid == geteuid(),
              info.st_mode & 0o777 == 0o600, info.st_nlink == 0, info.st_size == Self.mappingBytes else {
            throw PresenterFailure("Der gemeinsame Bildspeicher konnte nicht eingerichtet werden.")
        }
        descriptor = fd
        keepDescriptor = true
    }

    deinit { close(descriptor) }

    @discardableResult
    func select(enabled: Bool) -> Bool {
        var value = UInt32(enabled ? 1 : 0).littleEndian
        return withUnsafeBytes(of: &value) { field in
            var written: Int
            repeat { written = pwrite(descriptor, field.baseAddress, field.count, 4) }
            while written < 0 && errno == EINTR
            return written == field.count
        }
    }

    func copy(sequence: UInt32, into output: UnsafeMutableRawBufferPointer) throws {
        guard output.count == Self.pixelBytes, try publishedSequence() == sequence else {
            throw PresenterFailure("Das freigegebene Bild \(sequence) fehlt.")
        }
        try readExact(output, at: Self.controlBytes)
        guard try publishedSequence() == sequence else {
            throw PresenterFailure("Der Gast hat Bild \(sequence) vor der Quittierung ersetzt.")
        }
    }

    private func publishedSequence() throws -> UInt32 {
        var value: UInt32 = 0
        try withUnsafeMutableBytes(of: &value) { try readExact($0, at: 0) }
        return UInt32(littleEndian: value)
    }

    private func readExact(_ output: UnsafeMutableRawBufferPointer, at offset: Int) throws {
        guard let address = output.baseAddress else { throw PresenterFailure("Der Bildpuffer fehlt.") }
        var received = 0
        while received < output.count {
            let length = pread(descriptor, address.advanced(by: received), output.count - received, off_t(offset + received))
            if length > 0 {
                received += length
            } else if length >= 0 || errno != EINTR {
                throw PresenterFailure("Der gemeinsame Bildspeicher ist nicht vollständig lesbar.")
            }
        }
    }
}
